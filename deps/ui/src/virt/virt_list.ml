(* LUI virtualized list — a flat [data] array rendered as absolutely
   positioned rows inside a total-height spacer, driven by a
   @tanstack/virtual-core Virtualizer bound to an outer scroll element
   ([scroll_parent_id], the app scroll container by default).

   The DOM is emitted through the logseq-virt extension
   (Logseq_virt): .ls-virt-list container > .ls-virt-spacer >
   .ls-virt-row[data-index]. All virtualizer machinery — the attach,
   MutationObserver measurement, scroll_to_* registry, and the row
   visibility contract — lives in Logseq_virt; this module only
   assembles the LUI nodes. *)

open Lui_protocol
open Lui_elements

module D = Logseq_el
module P = Outliner_projection

let keyed = Lui_elements.keyed

type section_measurements =
  { spacing_for : string -> float Signal.signal
  ; on_row_measure : string -> string -> string -> float -> unit
  ; on_width_change : float -> unit
  ; observe_eager : Lui_ui.ui_context -> root_id:string -> unit
  }

let section_spacings ?(blocks_only = false) ctx ~minimum ~rows =
  let rows = Lazy.force rows in
  let epsilon = 0.25 in
  let row_info : (string, string * string) Hashtbl.t = Hashtbl.create 256 in
  let extents : (string, float) Hashtbl.t = Hashtbl.create 256 in
  let measured_rows : (string, unit) Hashtbl.t = Hashtbl.create 256 in
  let totals : (string, float) Hashtbl.t = Hashtbl.create 32 in
  let sections : (string, unit) Hashtbl.t = Hashtbl.create 32 in
  let measured_sections : (string, unit) Hashtbl.t = Hashtbl.create 32 in
  let spacing_states : (string, float Signal.state) Hashtbl.t = Hashtbl.create 32 in
  let pending : (string, unit) Hashtbl.t = Hashtbl.create 16 in
  let rows_now = ref [] in
  let width = ref None in
  let spacing_state section =
    match Hashtbl.find_opt spacing_states section with
    | Some state -> state
    | None ->
        let state = Signal.state ctx.Lui_ui.ui_scheduler 0. in
        ignore (Signal.own_signal ctx.Lui_ui.ui_scope (Signal.value state));
        Hashtbl.replace spacing_states section state;
        state
  in
  let set_spacing section =
    if not (Hashtbl.mem sections section) then false
    else
      let next =
        if Hashtbl.mem measured_sections section then
          Float.max 0.
            (minimum
             -. Option.value (Hashtbl.find_opt totals section) ~default:0.)
        else 0.
      in
      match Hashtbl.find_opt spacing_states section with
      | Some state when
          Float.abs (Signal.get (Signal.value state) -. next) > epsilon ->
          Signal.set state next;
          true
      | Some _ -> false
      | None when next > epsilon ->
          let state = spacing_state section in
          Signal.set state next;
          true
      | None -> false
  in
  let flush_spacings changed_sections =
    let changed =
      List.fold_left (fun changed section -> set_spacing section || changed)
        false changed_sections
    in
    if changed then Logseq_virt.flush_now ()
  in
  let schedule_spacing section =
    (* Apply all measured sections before the next paint. A timer lets the
       next date appear at the unpadded offset for one frame. *)
    if Hashtbl.length pending = 0 then
      Outline_viewport_state.after_attachment ctx (fun () ->
        let changed = Hashtbl.fold (fun key () acc -> key :: acc) pending [] in
        Hashtbl.reset pending;
        flush_spacings changed);
    Hashtbl.replace pending section ()
  in
  let identity = function
    | P.Header section ->
        P.key (P.Header section), P.key (P.Header section), "header"
    | P.Footer section ->
        P.key (P.Footer section), P.key (P.Header section), "footer"
    | P.Block row ->
        row.row_key, row.header_key, "block"
  in
  (* Appending a journal changes the previous day's is_last flag, but
     leaves its row identities and measured heights intact. *)
  let rec appended before after =
    match before, after with
    | [], (P.Header _ :: _ as added) -> Some added
    | old :: prev, row :: rest when old == row -> appended prev rest
    | (P.Header a :: prev, P.Header b :: rest)
    | (P.Footer a :: prev, P.Footer b :: rest)
      when a.page == b.page && a.is_last && not b.is_last
           && P.same_section {a with is_last=false} b -> appended prev rest
    | _ -> None
  in
  let add row =
    let key, section, kind = identity row in
    Hashtbl.replace row_info key (section, kind);
    Hashtbl.replace sections section ();
    if not blocks_only || kind = "block" then begin
      if Hashtbl.mem measured_rows key then Hashtbl.replace measured_sections section ();
      (* A partially measured day must reserve its chrome before the footer
         mounts, or minimum-height padding pushes the next day down. *)
      let extent =
        if Hashtbl.mem measured_rows key then Hashtbl.find extents key
        else
          let estimate = match row with
            | P.Footer section -> Outline_motion.journal_footer_height section
            | _ -> P.estimated_row_height row in
          Hashtbl.replace extents key estimate;
          estimate in
      Hashtbl.replace totals section
        (Option.value (Hashtbl.find_opt totals section) ~default:0. +. extent)
    end
  in
  let rebuild current =
    rows_now := current;
    Hashtbl.clear row_info;
    Hashtbl.clear totals;
    Hashtbl.clear sections;
    Hashtbl.clear measured_sections;
    List.iter add current;
    let prune present table =
      Hashtbl.filter_map_inplace (fun key value ->
        if Hashtbl.mem present key then Some value else None) table in
    prune row_info extents;
    prune row_info measured_rows;
    prune sections spacing_states;
    flush_spacings (Hashtbl.fold (fun section () acc -> section :: acc) sections [])
  in
  let update current =
    match appended !rows_now current with
    | Some added -> rows_now := current; List.iter add added
    | None -> rebuild current
  in
  let on_row_measure key section kind extent =
    match Hashtbl.find_opt row_info key with
    | Some (current_section, current_kind)
      when current_section = section && current_kind = kind
           && (not blocks_only || kind = "block")
           && Float.is_finite extent && extent > epsilon ->
        let previous = Hashtbl.find extents key in
        let first_section_measurement =
          not (Hashtbl.mem measured_sections section)
        in
        let extent_changed = Float.abs (previous -. extent) > epsilon in
        Hashtbl.replace extents key extent;
        Hashtbl.replace measured_rows key ();
        if extent_changed then
          Hashtbl.replace totals section
            (Option.value (Hashtbl.find_opt totals section) ~default:0.
             +. extent -. previous);
        Hashtbl.replace measured_sections section ();
        if first_section_measurement || extent_changed then
          schedule_spacing section
    | _ -> ()
  in
  let on_width_change next =
    match !width with
    | None -> width := Some next
    | Some previous when Float.abs (previous -. next) > 0.5 ->
        width := Some next;
        Hashtbl.clear extents;
        Hashtbl.clear measured_rows;
        Hashtbl.clear measured_sections;
        Hashtbl.clear pending;
        rebuild !rows_now
    | Some _ -> ()
  in
  let row_subscription =
    Signal.subscribe ~emit_initial:true rows update
  in
  Signal.on_dispose ctx.Lui_ui.ui_scope (fun () ->
    Signal.dispose_subscription row_subscription;
    Hashtbl.clear extents;
    Hashtbl.clear measured_rows;
    Hashtbl.clear row_info;
    Hashtbl.clear totals;
    Hashtbl.clear sections;
    Hashtbl.clear measured_sections;
    Hashtbl.clear spacing_states;
    Hashtbl.clear pending);
  let spacing_for section =
    if Hashtbl.mem sections section then Signal.value (spacing_state section)
    else Signal.constant ctx.Lui_ui.ui_scheduler 0.
  in
  let observe_eager ctx ~root_id =
    Logseq_virt.observe_projection_rows ctx ~root_id
      ~on_measure:on_row_measure ~on_width_change
  in
  { spacing_for; on_row_measure; on_width_change; observe_eager }

(* cljs gating (block.cljs use-virtual-list-opts): ?virtualized=true
   forces windowing; otherwise the standalone page outliner
   window-renders only when it has >=64 top-level rows. rtc-test mode
   disables both unless the flag is set. *)
let enabled_min ~virtualize ~min count =
  let force = Logseq_virt.force_virtualized () in
  (* force amplifies a virtualize:true caller — it must NOT virtualize a
     virtualize:false one (journal items' inner block lists would nest
     scrollers inside the outer journals scroller) *)
  virtualize
  && (force || count >= min)
  && not (Ui_services.env_rtc_test_mode () && not force)

let enabled ~virtualize count = enabled_min ~virtualize ~min:64 count

(* the keyed reconciler's identity for a row: the item key plus the
   splice-bumped render version, so a changed item remounts its row
   while untouched rows are adopted *)
let row_version_key versions (r : Logseq_virt.vrow) =
  Printf.sprintf "%s|%d" r.v_key
    (Option.value (Hashtbl.find_opt versions r.v_key) ~default:0)

let list_with_row ?preview ?(scroll_parent_id = "main-content-container") ?(overscan = 5)
    ?(estimate_size = fun _ -> 32.) ?(initial_rows = -1)
    ?(list_attrs = []) ?(list_class = "ls-virt-list")
    ?(pin_key = fun () -> None) ?(pin_sig = fun () -> None)
    ?(data_sig = fun (_ : Lui_ui.ui_context) -> None)
    ?(on_end = fun () -> ())
    ?(on_projection_measure = fun _ _ _ _ -> ())
    ?(on_projection_width = fun _ -> ())
    ?(same_item = fun (a : 'a) (b : 'a) -> a == b || a = b)
    ~key_of ~render (data : 'a array) : t =
 Lui_elements.scoped (fun ctx ->
  ignore initial_rows;
  let st =
    Signal.state ctx.ui_scheduler
      Logseq_virt.{ v_rows = []; v_total = 0. }
  in
  let margin = ref 0. in
  let list_id = Logseq_virt.fresh_id () in
  let data_sig = data_sig ctx in
  let data = ref data in
  (* bumped per uuid by the items-signal splice when a row's item
     changes — folds into the reload key so only touched rows remount.
     [same_item] decides "same" — callers whose rows repaint internally
     from their own signals (journals' journal_page_sig) pass a key-only
     equality so splices never remount the whole row *)
  let versions : (string, int) Hashtbl.t = Hashtbl.create 16 in
  let vstate_sig = (Signal.value (st)) in
  let height_s =
    Signal.map
      (fun (s : Logseq_virt.vstate) -> FloatValue s.v_total)
      vstate_sig
  in
  let row_mount (row_sig : Logseq_virt.vrow Signal.signal) : t =
    let row = Signal.get row_sig in
    (* the row's data-index attr + absolute translateY style are read by
       the MutationObserver/Virtualizer measure path — both are props on
       the logseq-virt row node *)
    match row.v_preview, preview with
    | Some height, Some (paint, _) ->
        Logseq_virt.emit ~role:"row" ~props:[] ~signal_props:[
          "offset", Signal.map (fun r -> FloatValue (r.Logseq_virt.v_start -. !margin)) row_sig ]
          [paint !data.(row.v_index) height]
    | _ ->
    Logseq_virt.row ~key:("vr-" ^ row_version_key versions row)
      ~index_s:
        (Signal.map
           (fun (r : Logseq_virt.vrow) -> IntValue r.v_index)
           row_sig)
      ~offset_s:
        (Signal.map
           (fun (r : Logseq_virt.vrow) ->
             FloatValue (r.v_start -. !margin))
           row_sig)
      [ (if row.v_index < Array.length !data then
           render row_sig !data.(row.v_index)
         else box ~key:("vrx-" ^ row.v_key) [])
      ]
  in
  Outline_viewport_state.after_attachment ctx (fun () ->
    Logseq_virt.attach ctx st margin list_id scroll_parent_id data
      versions key_of overscan estimate_size pin_key pin_sig data_sig
      ?can_preview:(Option.map snd preview) ~on_projection_measure ~on_projection_width same_item on_end);
  (Logseq_virt.container ~key:("vl-" ^ list_id) ~id:list_id
    ~style_class:list_class ~data_attrs:list_attrs
    [ Logseq_virt.spacer ~key:("vs-" ^ list_id) ~height_s
        [ keyed
            ~source:(Logseq_el.own ctx (Signal.map (fun s -> s.Logseq_virt.v_rows) vstate_sig))
            ~key:(fun r -> row_version_key versions r, r.v_preview)
            ~cmp:compare ~mount:row_mount
        ]
    ]))

let list ?prepaint:_ ~render = list_with_row ~render:(fun _ item -> render item)

let table ~initial_rows ~key_of ~row_height ~items ~on_end ~render_live:_ ~render =
  list ~initial_rows ~key_of ~estimate_size:(fun _ -> float row_height)
    ~data_sig:(fun ctx -> Some (Signal.own_signal ctx.Lui_ui.ui_scope (Signal.map Array.of_list items)))
    ~on_end ~render (Array.of_list (Signal.get items))

type 'a window = { first : int; count : int; items : 'a array }

let table_windows_supported () = true

let deferred_row ~scope:_ ~estimate:_ ~wrap render = wrap (render ())
let table_window_overscan = 5

let windowed ~label ~entry_href ~row_height ~rows ~count ~offset:_ ~request
    ~on_viewport ~key_of ~render ~render_live:_ : t =
 Lui_elements.custom (fun ctx parent ->
  let list_id = Logseq_virt.fresh_id () in
  let height = Signal.own_signal ctx.ui_scope
      (Signal.map (fun count -> FloatValue (float count *. row_height)) count) in
  Outline_viewport_state.after_attachment ctx (fun () ->
    Logseq_virt.attach_window ctx ~list_id ~label ~entry_href ~row_height ~request ~on_viewport);
  Lui_elements.mount ctx ?parent (Logseq_virt.container ~key:("vl-" ^ list_id) ~id:list_id [])
  |> fun list ->
  ignore (Lui_elements.mount ctx ~parent:list (Logseq_virt.spacer ~key:("vs-" ^ list_id) ~height_s:height
    [ keyed ~source:rows ~cmp:String.compare
        ~key:(fun (_, item) -> key_of item ^ "|" ^ string_of_int (Hashtbl.hash item))
        ~mount:(fun item_s ->
          let _, item = Signal.get item_s in
          Logseq_virt.row ~key:("vr-" ^ key_of item)
            ~index_s:(Signal.map (fun (i, _) -> IntValue i) item_s)
            ~offset_s:(Signal.map (fun (i, _) -> FloatValue (float i *. row_height)) item_s)
            [ render item ]) ]));
  list)

(* Signal-driven row stream: feeds the items signal into [list]'s
   data_sig splice path so a delta republishes only the touched rows
   instead of remounting the whole list — mirrors the native twin's
   keyed rows_sig. *)
let rows_sig ~key ~cmp ~mount ?preview ?(on_end = fun () -> ())
    ?(initial_rows = -1) ?overscan
    ?(on_projection_measure = fun _ _ _ _ -> ())
    ?(on_projection_width = fun _ -> ()) ~estimate_size
    (source : 'a list Signal.signal) : t =
 Lui_elements.custom (fun ctx parent ->
  ignore initial_rows;
  if Ui_services.env_rtc_test_mode () && not (Logseq_virt.force_virtualized ()) then
    Lui_elements.mount ctx ?parent (keyed ~source ~key ~cmp ~mount)
  else
  let arr_sig = Logseq_el.own ctx (Signal.map Array.of_list source) in
  (* The virtualizer already tracks moves by key. Only mounted rows need
     to resolve their current value. While a splice is being published the
     old position can point at another key, or be past the end. *)
  let render row_sig initial : t = Lui_elements.scoped (fun row_ctx ->
    let item_key = key initial in
    let current = ref initial in
    let item_sig = Logseq_el.own row_ctx (Signal.map2
      (fun (row : Logseq_virt.vrow) items ->
         let i = row.v_index in
         if i < Array.length items && cmp item_key (key items.(i)) = 0 then
           current := items.(i);
         !current)
      row_sig arr_sig) in
    mount (Logseq_el.own row_ctx (Signal.cutoff ( == ) item_sig)))
  in
  let pin_key () = match preview with
    | None -> None
    | Some (_, active) -> (match Signal.get active with "" -> None | key -> Some key) in
  Lui_elements.mount ctx ?parent (list_with_row ?preview:(Option.map fst preview)
    ~pin_key ~pin_sig:(fun () -> Option.map snd preview)
    ~key_of:key ~estimate_size:(fun i -> estimate_size (Signal.sample arr_sig).(i)) ~on_end ?overscan
    ~on_projection_measure ~on_projection_width
    ~same_item:(fun a b -> cmp (key a) (key b) = 0)
    ~data_sig:(fun _ -> Some arr_sig)
    ~render
    [||]))
