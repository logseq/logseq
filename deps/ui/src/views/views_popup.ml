(* Popup surfaces shared by web and native hosts.

   The public API stays imperative — show_menu / show_select /
   show_custom push entries onto the open stack — but
   every entry renders as a LUI popover/dialog through [layer], a view
   the chrome mounts inside .cp__overlays. Retained anchor targets leave
   geometry, collision and scroll tracking to the host. Outside-press
   and Escape dismissal ride the
   platform popup layers via ~on_dismiss (topmost layer only), and MSub
   menus nest a popover under their trigger node so the platform
   resolves the anchor/owner chain itself. *)

module U = Ui_services
module I = I18n
open Lui_elements

type menu_item =
  | MItem of string * (unit -> unit)
  | MCheck of string * bool * (bool -> unit)
  | MLiveCheck : string * 'a Signal.signal * ('a -> bool) * (unit -> unit) -> menu_item
  | MCheckGroup of string * string * bool * (bool -> unit)
  | MSub of string * menu_item list
  | MCustom of string * Lui_elements.t * (unit -> bool)
  | MSep

type select_item =
  { si_label : string
  ; si_value : string
  ; si_extra : Wire.t option
  }

(* p_key starts as a no-op; each entry's mount installs its document
   keydown through [register_key] so the handler can close over the
   signals the mount created. *)
type popup =
  { p_id : int
  ; p_anchor : string option
  ; p_view : t
  ; p_key : (U.ev -> unit) ref
  }

let open_popups : popup list ref = ref []
(* one cell per scheduler, memoized: a single global cell binds the first
   mounting instance's scheduler, and any view head or chrome layer mounted
   on another scheduler (tests, reload, prepared route handoffs) would then
   derive cross-scheduler map inputs — "map inputs must share one
   scheduler". publish() fans every write out to all cells, so each
   scheduler observes the same stack through its own cell. *)
let stack_cells : (Signal.scheduler * popup list Signal.state) list ref = ref []
let open_cells : (Signal.scheduler * bool Signal.state) list ref = ref []
let listeners_installed = ref false
let next_id = ref 0
let noop (_ : U.ev) = ()

let publish () =
  List.iter (fun (_, st) -> Signal.set st (!open_popups <> [])) !open_cells;
  List.iter (fun (_, st) -> Signal.set st !open_popups) !stack_cells;
  Runtime.flush ()

let cell_for cells sched init =
  match List.find_opt (fun (owner, _) -> owner == sched) !cells with
  | Some (_, st) -> st
  | None ->
      let st = Signal.state sched init in
      cells := (sched, st) :: !cells;
      st

let ensure_open_st sched = cell_for open_cells sched (!open_popups <> [])

let open_signal sched = Signal.value ((ensure_open_st sched))

let stack_signal sched =
  Signal.value (cell_for stack_cells sched !open_popups)

let open_for_anchors sched anchors =
  Signal.map (List.exists (fun p ->
    Option.fold ~none:false ~some:(fun anchor -> List.mem anchor anchors) p.p_anchor))
    (stack_signal sched)

let close_entry id =
  open_popups := List.filter (fun e -> e.p_id <> id) !open_popups;
  publish ()

let close_top () =
  match List.rev !open_popups with
  | [] -> ()
  | _ :: rest ->
      open_popups := List.rev rest;
      publish ()

let close_all () =
  if !open_popups <> [] then begin
    open_popups := [];
    publish ()
  end

let close_if_anchor_open anchor =
  if List.exists (fun popup -> popup.p_anchor = Some anchor) !open_popups then begin
    close_all ();
    true
  end
  else false

(* capture-phase document keydown feeds only the TOP entry (nested
   submenus delegate inside it). Escape and outside-press are owned by
   each popover's own ~on_dismiss. *)
let on_doc_keydown (ev : U.ev) =
  match List.rev !open_popups with
  | top :: _ -> !(top.p_key) ev
  | [] -> ()

let ensure_listeners () =
  if not !listeners_installed then begin
    listeners_installed := true;
    U.dom_on_document_event ~capture:true "keydown" on_doc_keydown
  end

let push ?anchor view =
  ensure_listeners ();
  incr next_id;
  let id = !next_id in
  open_popups
    := !open_popups @ [ { p_id = id; p_anchor = anchor; p_view = view; p_key = ref noop } ];
  publish ();
  id

let register_key id f =
  match List.find_opt (fun e -> e.p_id = id) !open_popups with
  | Some e -> e.p_key := f
  | None -> ()

(* ---------- retained anchor placement ---------- *)

let anchor_identifier (anchor : U.el) =
  match anchor.U.attr "id" with
  | Some identifier when identifier <> "" -> identifier
  | _ -> invalid_arg "Popup anchors require a retained accessibility identifier"

(* A caller-anchored popover positioned by the host.
   [card] paints the .ui__dropdown-menu-content card chrome as props
   (menu surfaces); select/custom popups keep caller-driven classes. *)
type popup_anchor = Target of string | Rectangle of (float * float * float * float)

let anchored_popover ~key ~id ~anchor ~align_end ~cls ~card ?role ?(padding = 4)
    ?max_height_viewport ~on_dismiss children : t =
  let source, alignment = match anchor with
    | Target target -> Lui_elements.Target target, (if align_end then `end_ else `start)
    | Rectangle (x, y, width, height) -> Rect {x; y; width; height}, `center in
  Ui_components.with_props
    ((if card then [ Ui_components.card_shadow ] else [])
     @ (match max_height_viewport with
       | Some height -> [ Ui_components.Prop.max_height_viewport height ]
       | None -> []))
    (popover ~key ?role ~accessibility_identifier:id
       ~transition:Ui_components.popover_transition
       ~target:(Anchor {side = `below; source; align = alignment; offset = 0.; align_offset = 0.})
       ?background:(if card then Some "hsl(var(--popover))" else None)
       ?foreground:(if card then Some "inherit" else None)
       ?border_color:(if card then Some "hsl(var(--border))" else None)
       ?border_width:(if card then Some 1 else None)
       ?corner_radius:(if card then Some 6 else None)
       ?min_width:(if card then Some 128 else None)
       ?padding:(if card then Some padding else None)
       ~data_attrs:[ ("data-keep-selection", ""); ("tabindex", "-1") ]
       ~style_class:cls ~on_dismiss children)

(* ---------- menus ---------- *)

let item_rid scope fidx = Printf.sprintf "%s-i%d" scope fidx
let sub_rid scope fidx = Printf.sprintf "%s-s%d" scope fidx

(* one menu level's state — the highlighted focusable row, the open
   sub-trigger, and per-checkbox values. A single state so every row's
   reactive attrs derive from the same source. *)
type menu_state =
  { mf : int
  ; msub : int
  ; sub_focus : bool
  ; mcheck : (int * bool) list
  }

let checked_of (st : menu_state) fidx =
  match List.assoc_opt fidx st.mcheck with
  | Some v -> v
  | None -> false

let is_sub it = match it with MSub _ -> true | _ -> false

(* one menu level — MSub recurses into this for its sub-content. The
   level registers its own keydown handler; while a sub is open the
   parent handler delegates into the sub's (registered under its
   focusable index) so arrows/enter always hit the deepest menu. *)
let initial_menu_state = { mf = -1; msub = -1; sub_focus = false; mcheck = [] }

let rec menu_level_scoped ?state ~scope ~cls ~register ~on_back (items : menu_item list) : t =
 Lui_elements.scoped (fun context ->
  let sched = context.Lui_ui.ui_scheduler in
  let mst = match state with
    | None -> Signal.state sched initial_menu_state
    | Some state ->
        (* The parent menu owns the checks. Reopening starts with fresh navigation. *)
        Signal.update state (fun st -> {initial_menu_state with mcheck = st.mcheck});
        state in
  let msig = Signal.value mst in
  let sub_keys : (int, U.ev -> unit) Hashtbl.t = Hashtbl.create 4 in
  let counter = ref 0 in
  let entries =
    List.map
      (fun it ->
        match it with
        | MSep | MCustom _ -> (it, -1)
        | _ ->
            let i = !counter in
            incr counter;
            (it, i))
      items
  in
  let nfocus = !counter in
  let upd f = Signal.update mst f in
  let focus_row i =
    upd (fun st -> { st with mf = i });
    match U.dom_by_id (item_rid scope i) with
    | Some el -> el.U.focus ()
    | None -> ()
  in
  let focus_sub i =
    match U.dom_by_id (item_rid (sub_rid scope i) 0) with
    | Some el -> el.U.focus ()
    | None -> ()
  in
  let close_timer = ref None in
  let cancel_close () =
    Option.iter U.timers_clear_timeout !close_timer;
    close_timer := None
  in
  Signal.on_dispose context.ui_scope cancel_close;
  let leave_sub i children =
    let state = Signal.get_state mst in
    if state.msub = i && not state.sub_focus then (
      cancel_close ();
      (* Allow the pointer to cross from the trigger to the detached panel. *)
      close_timer := Some (U.timers_timeout (fun () ->
        close_timer := None;
        let state = Signal.get_state mst in
        let unsaved = function MCustom (_, _, has_edits) -> has_edits () | _ -> false in
        if state.msub = i && not state.sub_focus && not (List.exists unsaved children) then (
          upd (fun st -> { st with msub = -1; mf = if st.mf = i then -1 else st.mf });
          Runtime.flush ())) 300))
  in
  let enter_sub ~focus i =
    cancel_close ();
    let mounted = (Signal.get_state mst).msub = i in
    upd (fun st -> { st with mf = i; msub = i; sub_focus = focus });
    if mounted && focus then focus_sub i
  in
  let key (ev : U.ev) =
    match ev.U.key with
    | Some
        (( "Home" | "End" | "ArrowDown" | "ArrowUp" | "ArrowRight" | "Enter"
         | " " | "ArrowLeft" ) as k) -> (
        let st = Signal.get_state mst in
        match st.msub >= 0 && Hashtbl.mem sub_keys st.msub, ev.U.target with
        | true, _ -> (Hashtbl.find sub_keys st.msub) ev
        | _, Some t when t.U.editable () -> ()
        | _ when nfocus = 0 -> ()
        | _ -> (
            let current = match ev.U.target with
              | Some target -> List.find_map (fun (_, i) ->
                  if i >= 0 && target.U.attr "id" = Some (item_rid scope i)
                  then Some i else None) entries
              | None -> None in
            let focused = match current with Some i -> i | None -> st.mf in
            ev.U.prevent_default ();
            (match k with
            | "Home" -> focus_row 0
            | "End" -> focus_row (nfocus - 1)
            | "ArrowDown" ->
                focus_row (if focused < 0 then 0 else (focused + 1) mod nfocus)
            | "ArrowUp" ->
                focus_row (if focused <= 0 then nfocus - 1 else focused - 1)
            | "ArrowLeft" -> Option.iter (fun back -> back ()) on_back
            | "ArrowRight" ->
                if
                  List.exists (fun (it, i) -> i = focused && is_sub it) entries
                then enter_sub ~focus:true focused
            | _ -> (
                if List.exists (fun (it, i) -> i = focused && is_sub it) entries
                then enter_sub ~focus:true focused
                else match U.dom_by_id (item_rid scope focused) with
                  | Some el -> el.U.click ()
                  | None -> ()));
            Runtime.flush ()))
    | _ -> ()
  in
  register key;
  let check_groups =
    List.filter_map
      (fun (it, i) ->
        match it with
        | MCheckGroup (group, _, _, _) when i >= 0 -> Some (i, group)
        | _ -> None)
      entries
  in
  let row_attrs ~fidx ~role =
    map
      (fun (st : menu_state) ->
        [ ("role", role); ("tabindex", if st.mf = fidx then "0" else "-1") ]
        @ (if st.mf = fidx then [ ("data-highlighted", "") ] else [])
        @ (if st.msub = fidx then [ ("aria-expanded", "true") ] else [])
        @
        (match List.assoc_opt fidx st.mcheck with
         | Some c -> [ ("aria-checked", if c then "true" else "false") ]
         | None -> []))
      msig
  in
  (* hover highlight goes through the same state as keyboard focus so
     both paint data-highlighted/.chosen identically on every host *)
  let cls_of base fidx elem =
    Ui_parts.class_signal msig
      (fun (st : menu_state) ->
        cls ^ base ^ if st.mf = fidx then " chosen" else "")
      elem
  in
  let check_row label fidx on_press =
    cls_of "ui__dropdown-menu-checkbox-item" fidx
      (Ui_components.menu_item ~key:(item_rid scope fidx)
         ~accessibility_identifier:(item_rid scope fidx)
         ~data_attrs_signal:(row_attrs ~fidx ~role:"menuitemcheckbox")
         ~selection_placement:`leading ~gap:8
         ~padding_horizontal:8 ~padding_vertical:6 ~corner_radius:4
         ~checked_signal:(map (fun st -> checked_of st fidx) msig)
         ~on_press
         ~on_pointer_enter:(fun _ -> upd (fun st -> { st with mf = fidx }))
         ~text:label [])
  in
  let check_item group label init on fidx =
    upd (fun st ->
      if List.mem_assoc fidx st.mcheck then st
      else { st with mcheck = (fidx, init) :: st.mcheck });
    check_row label fidx (fun _ ->
      match group with
      | Some group ->
          let peers =
            List.filter_map
              (fun (idx, peer_group) ->
                if idx <> fidx && peer_group = group then Some idx else None)
              check_groups
          in
          upd (fun st ->
              let kept =
                List.filter
                  (fun (idx, _) -> idx <> fidx && not (List.mem idx peers))
                  st.mcheck
              in
              { st with
                mcheck =
                  (fidx, true)
                  :: List.map (fun idx -> (idx, false)) peers
                  @ kept
              });
          on true
      | None ->
          let v = not (checked_of (Signal.get_state mst) fidx) in
          upd (fun st ->
              { st with
                mcheck =
                  (fidx, v)
                  :: List.filter (fun (idx, _) -> idx <> fidx) st.mcheck
              });
          on v)
  in
  let view_of ((it, fidx) : menu_item * int) : t =
    match it with
    | MSep ->
        (* ls-property-dropdown ruleset gives separators 0.5rem 0 instead
           of the dropdown's default 0.25rem -0.25rem *)
        if String.starts_with ~prefix:"ls-property-dropdown" cls then
          Menu_item.separator ~key:(Printf.sprintf "%s-sep-%d" scope fidx)
            ~mv:8 ~mh:0 ()
        else
          Menu_item.separator ~key:(Printf.sprintf "%s-sep-%d" scope fidx)
            ~mv:4 ~mh:(-4) ()
    | MCustom (_, content, _) -> content
    | MItem (label, on) ->
        cls_of "ui__dropdown-menu-item" fidx
          (Ui_components.menu_item ~key:(item_rid scope fidx)
             ~accessibility_identifier:(item_rid scope fidx)
             ~data_attrs_signal:(row_attrs ~fidx ~role:"menuitem")
             ~on_press:(fun _ ->
               close_all ();
               on ())
             ~on_pointer_enter:(fun _ -> upd (fun st -> { st with mf = fidx }))
             ~text:label [])
    | MLiveCheck (label, state, selected, choose) ->
        let checked = Lui_ui.map context selected state in
        ignore (Signal.own context.Lui_ui.ui_scope
          (Signal.subscribe ~emit_initial:true checked (fun value ->
             upd (fun st -> {st with mcheck = (fidx, value) :: List.remove_assoc fidx st.mcheck}))));
        check_row label fidx (fun _ -> choose ())
    | MCheck (label, init, on) ->
        check_item None label init on fidx
    | MCheckGroup (group, label, init, on) ->
        check_item (Some group) label init on fidx
    | MSub (label, children) ->
        let state = Signal.state sched initial_menu_state in
        cls_of "ui__dropdown-menu-sub-trigger" fidx
          (Ui_components.with_props [Ui_components.Prop.accessibility_label label]
          (Ui_components.menu_item ~key:(item_rid scope fidx)
             ~accessibility_identifier:(item_rid scope fidx)
             ~gap:0
             ~padding_horizontal:8 ~padding_vertical:6 ~corner_radius:4
             ~data_attrs_signal:(row_attrs ~fidx ~role:"menuitem")
             ~on_press:(fun _ -> enter_sub ~focus:false fidx)
             ~on_pointer_enter:(fun _ -> enter_sub ~focus:false fidx)
             ~on_pointer_leave:(fun _ -> leave_sub fidx children)
             [ Menu_item.submenu_content ~label
             ; if_
                 ~test:(map (fun st -> st.msub = fidx) msig)
                 (Ui_components.with_props [ Ui_components.sub_card_shadow ]
                    (popover ~key:(sub_rid scope fidx)
                       ~transition:Ui_components.popover_transition
                       ~accessibility_identifier:(sub_rid scope fidx)
                       ~on_pointer_enter:(fun _ ->
                         cancel_close ();
                         upd (fun st -> { st with sub_focus = false }))
                       ~on_pointer_leave:(fun _ -> leave_sub fidx children)
                       ~on_appear:(fun _ ->
                         let state = Signal.get_state mst in
                         if state.msub = fidx && state.sub_focus then focus_sub fidx)
                       ~target:(Anchor { side = `right; source = Parent;
                         align = `start
                       ; offset = Ui_components.nested_menu_side_offset ~parent_padding:4
                       ; align_offset = 0. }) ~role:`menu ~min_width:128
                       ~padding:4 ~background:"hsl(var(--popover))"
                       ~border_color:"hsl(var(--border))" ~border_width:1
                       ~corner_radius:6
                       ~style_class:(cls ^ "ui__dropdown-menu-sub-content")
                       ~data_attrs:
                         [ ("data-keep-selection", ""); ("tabindex", "-1") ]
                       ~on_dismiss:(fun _ -> upd (fun st -> { st with msub = -1 }))
                       [ menu_level_scoped ~state ~scope:(sub_rid scope fidx) ~cls
                           ~register:(fun h -> Hashtbl.replace sub_keys fidx h)
                           ~on_back:(Some (fun () ->
                             upd (fun st -> { st with msub = -1 });
                             focus_row fidx))
                           children ])) ]))
  in
  (box ~key:(scope ^ "-items") (List.map view_of entries)))

let menu_level ~pid ~cls ~register items =
  menu_level_scoped ~scope:(Printf.sprintf "vp%d" pid) ~cls ~register ~on_back:None items

let rec native_menu_items : 'kind.
    open_form:(t -> unit) -> string -> menu_item list ->
    ([< `general | `dropdown_menu_item ] as 'kind) el list =
  fun ~open_form path items ->
  List.mapi (fun index item ->
    let key = path ^ "-" ^ string_of_int index in
    let run f () = close_all (); f () in
    match item with
    | MSep -> divider ~key []
    | MItem (text, on) ->
        menu_item ~key ~text ~on_press:(run on) []
    | MLiveCheck (text, state, selected, choose) ->
        menu_item ~key ~text ~checked:(selected (Signal.sample state)) ~on_press:(run choose) []
    | MCheck (text, checked, on) ->
        menu_item ~key ~text ~checked
          ~on_press:(run (fun () -> on (not checked))) []
    | MCheckGroup (_, text, checked, on) ->
        menu_item ~key ~text ~checked
          ~on_press:(run (fun () -> if not checked then on true)) []
    | MSub (text, [MCustom (_, content, _)])
    | MCustom (text, content, _) ->
        menu_item ~key ~text
          ~on_press:(run (fun () -> open_form content)) []
    | MSub (text, items) ->
        Ui_components.submenu ~key ~text (native_menu_items ~open_form key items)
    ) items

let show_menu ~(anchor : U.el) ?(align_end = false) ?(cls_prefix = "")
    ?(toggle = false) items =
  let anchor_target = anchor_identifier anchor in
  let toggled_closed = toggle && close_if_anchor_open anchor_target in
  if not toggled_closed then begin
    close_all ();
    let id = !next_id + 1 in
    ignore
      (push ~anchor:anchor_target
         (Lui_elements.scoped (fun _ ->
           let key = Printf.sprintf "vp-menu-%d" id in
           if U.env_component_menus () then
               let open_form content =
                 let form_id = !next_id + 1 in
                 let form_key = Printf.sprintf "vp-form-%d" form_id in
                 ignore (push ~anchor:anchor_target
                   (anchored_popover ~key:form_key ~id:form_key
                     ~anchor:(Target anchor_target) ~align_end
                     ~cls:cls_prefix ~card:true ~on_dismiss:(fun _ -> close_entry form_id)
                     [content])) in
               let entries = native_menu_items ~open_form key items in
               let align = if align_end then `end_ else `start in
               Ui_components.menu_surface
                 (popover ~key ~role:`menu ~data_attrs:["data-app-menu", "true"]
                    ~target:(Anchor {side = `below; source = Target anchor_target;
                      align; offset = 0.; align_offset = 0.})
                    ~on_dismiss:(fun _ -> close_entry id) entries)
           else
               anchored_popover ~key ~role:`menu
                 ~id:key ~anchor:(Target anchor_target) ~align_end ~card:true
                 ~cls:(cls_prefix ^ "ui__dropdown-menu-content")
                 ~on_dismiss:(fun _ -> close_entry id)
                 [menu_level ~pid:id ~cls:cls_prefix ~register:(register_key id) items])))
  end

(* ---------- select-style search popup ---------- *)

let fixed_items items context =
  Signal.constant context.Lui_ui.ui_scheduler items

let show_custom_rect ~rect ~cls content =
  close_all ();
  let id = !next_id + 1 in
  ignore (push (anchored_popover ~key:(Printf.sprintf "vp-c-%d" id)
    ~id:(Printf.sprintf "vp-c-%d" id) ~anchor:(Rectangle rect)
    ~align_end:false ~cls ~card:true ~on_dismiss:(fun _ -> close_entry id) [content]))

let show_select ~(anchor : U.el) ~items ~placeholder ?(multiple = false)
    ?(surface = `menu)
    ?(item_icon = fun _ -> None) ?(icon_color = fun _ -> None)
    ?(show_check = false)
    ?(selected_values = [])
    ?(input_padding_horizontal = 8)
    ?width ?(fit_results = false) ?limit
    ?on_apply ?(extra : (unit -> t option) option)
    ?(wrap_cls = "") ?(align_end = false) ?(footer = [])
    ?(custom_content = fun _ -> None) ?(toggle = false)
    ?search_only ?(prefer_exact_match = false) ~on_chosen () =
  let anchor_target = anchor_identifier anchor in
  let toggled_closed = toggle && close_if_anchor_open anchor_target in
  if not toggled_closed then close_all ();
  let id = !next_id + 1 in
  let view = Lui_elements.scoped (fun context ->
    let sched = context.Lui_ui.ui_scheduler in
    let source = items context in
    let query = Signal.state sched "" in
    let chosen = Signal.state sched 0 in
    let sel_values = Signal.state sched selected_values in
    let qsig = Signal.value (query)
    and csig = Signal.value (chosen)
    and ssig = (Signal.value (sel_values)) in
    let filter q choices =
      let choices = match search_only with
        | Some hidden when q = "" -> List.filter (fun item -> not (hidden item)) choices
        | _ -> choices in
      match limit with
      | Some n when q = "" -> List.take n choices
      | Some limit -> Fuzzy.fuzzy_search ~extract:(fun it -> it.si_label) ~limit choices q
      | None when q = "" -> choices
      | None ->
          let matches = List.filter (fun it -> Fuzzy.score q it.si_label > 0.) choices in
          if prefer_exact_match then
            let query = String.lowercase_ascii q in
            let exact, others = List.partition
                (fun it -> String.lowercase_ascii it.si_label = query) matches in
            exact @ others
          else matches
    in
    let filtered = Logseq_el.own context (Signal.map2 filter qsig source) in
    let bounded count picked = max 0 (min picked (count - 1)) in
    let measurement = Ui_effect.request () in
    let content_id i = Printf.sprintf "ac-content-%d-%d" id i in
    let input_id = Printf.sprintf "vpsel-i%d" id in
    let choose i it =
      let ticket = Ui_effect.issue measurement in
      if multiple then begin
        let sel = Signal.get_state sel_values in
        let now = List.mem it.si_value sel in
        let selected=if now then List.filter (fun v -> v <> it.si_value) sel
          else it.si_value :: sel in
        Signal.set sel_values selected;
        on_chosen it (not now)
          (List.filter (fun choice -> List.mem choice.si_value selected) (Signal.get source));
        if List.exists (fun popup -> popup.p_id=id) !open_popups then
          Option.iter (fun input -> input.U.focus ()) (U.dom_by_id input_id)
      end
      else match custom_content it with
      | None -> close_all (); on_chosen it true [it]
      | Some (cls, content) ->
          Ui_effect.task ~scope:context.Lui_ui.ui_scope (U.dom_measure_rect (content_id i))
            ~ok:(fun rect ->
              if Ui_effect.is_current measurement ticket
                 && List.exists (fun popup -> popup.p_id=id) !open_popups then
                show_custom_rect ~rect ~cls content)
            ~error:raise
    in
    let navigate direction =
      let count = List.length (Signal.get filtered) in
      if count > 0 then
        Signal.set chosen (bounded count (bounded count (Signal.get_state chosen) + direction))
    in
    let submit () =
      let visible = Signal.get filtered in
      let i = bounded (List.length visible) (Signal.get_state chosen) in
      match List.nth_opt visible i with
      | Some it -> choose i it
      | None -> ()
    in
    let select_typography =
      [ Ui_components.Prop.font_size "14px"
      ; Ui_components.Prop.line_height "20px" ]
    in
    let row count i (it : select_item) =
      Ui_components.with_props
        (Ui_components.Prop.hover_background "var(--lx-select-active-bg)"
         :: Ui_components.Prop.selected_background "var(--lx-select-active-bg)"
         :: select_typography)
        (Ui_parts.string_prop Lui_protocol.AccessibilityLabel ~value:it.si_label
        (list_item ~key:("ac-" ^ string_of_int i)
           ~accessibility_identifier:("ac-" ^ string_of_int i)
           ~style_class:"ls-view-select-option"
           ~height:32 ~min_height:32 ~padding_vertical:6 ~padding_horizontal:8
           ~corner_radius:4
           ~foreground:(reactive (fun picked ->
             if i = bounded count picked then "var(--ls-secondary-text-color)"
             else "hsl(var(--popover-foreground) / 0.75)") csig)
           ~selected:(reactive (fun picked -> i = bounded count picked) csig)
           ~on_pointer_enter:(fun _ -> Signal.set chosen i)
           ~on_press:(fun _ -> choose i it)
           [ row ~accessibility_identifier:(content_id i) ~gap:4 ~cross:`center ~grow:1. ~min_width:0
             ((if multiple then
               [ Ui_components.checkbox ~key:"checked" ~width:16 ~height:16 ~label:it.si_label
                   ~checked:(reactive (fun sel -> List.mem it.si_value sel) ssig)
                   ~on_toggle:(fun _ -> choose i it) [] ]
             else [])
            @ Option.fold ~none:[] ~some:(fun name -> [icon ~name ~point_size:16
                ?foreground:(icon_color name) []]) (item_icon it)
            @ [ text ~key:"label" ~value:it.si_label ~grow:1. ~min_width:0 ~white_space:`nowrap [] ]
            @ (if show_check && not multiple then
                 [ row ~width:16 ~height:16 ~margin_left:8 ~main:`center ~cross:`center
                     (if List.mem it.si_value selected_values then
                        [ icon ~name:(Icons.name_ref "check") ~point_size:16 [] ]
                      else []) ]
               else [])) ]))
    in
    let results =
      reactive (fun visible ->
        if visible = [] then
          if multiple && Option.is_none on_apply then spacer ~height:0 []
          else text ~style_class:"ls-ac-empty" ~value:(I.t "search/no-result")
            ~padding_vertical:6 ~padding_horizontal:8 []
        else
          let height = 32 * List.length visible in
          list ~accessibility_identifier:"ui__ac-inner"
            ~style_class:"cp__select-results"
            ~height:(if fit_results then height else min 280 height)
            ?min_height:(if fit_results then Some 0 else None)
            ~scroll_target:(reactive (fun picked ->
              "ac-" ^ string_of_int (bounded (List.length visible) picked)) csig)
            ~scroll_token_signal:csig ~scroll_anchor:`nearest
            (List.mapi (row (List.length visible)) visible)) filtered
    in
    let select_col =
      Ui_components.with_props
        (Ui_components.Prop.max_height_viewport 0.75 :: select_typography)
        (column ~key:("vpsel-" ^ string_of_int id)
           ~style_class:"cp__select cp__select-main"
           ?width
           ?min_width:(if Option.is_some width then None else Some 128)
           ?max_width:(if Option.is_some width then None else Some 320)
           ~cross:`stretch
           ([ Ui_components.with_props
                (Ui_components.Prop.focus_shadow "none" :: select_typography)
                (Ui_components.input ~key:input_id ~accessibility_identifier:input_id
                   ~style_class:"cp__select-input" ~placeholder
                   ~text:(reactive Fun.id qsig)
                   ~autofocus:true ~height:32 ~min_width:0
                   ?min_height:(if fit_results then Some 32 else None)
                   ~padding_horizontal:input_padding_horizontal ~padding_vertical:4
                   ~background:"transparent" ~border_width:0 ~corner_radius:0
                   ~foreground:"var(--ls-secondary-text-color)"
                   ~on_input:(function
                     | v ->
                         Signal.set query v;
                         Signal.set chosen 0)
                   ~on_navigate:(function
                     | Previous -> navigate (-1)
                     | Next -> navigate 1
                     | _ -> ())
                   ~on_submit:(fun _ -> submit ()) [])
            ; column ~padding_vertical:4 ~cross:`stretch
                ?min_height:(if fit_results then Some 0 else None) [ results ] ]
            @ (match multiple,on_apply with
              | true,Some apply ->
              [ Lui_elements.row ~style_class:"cp__select-apply" ~padding:8 ~cross:`center ~main:`space_between
                  [ text ~foreground:"var(--ls-secondary-text-color)"
                      ~value:(reactive (fun vs -> I.t1 "select/selected-count" (string_of_int (List.length vs))) ssig) []
                  ; Ui_components.button ~variant:`primary ~size:`sm
                      ~key:("vpsel-a-" ^ string_of_int id) ~text:(I.t "ui/apply")
                      ~disabled:(reactive (fun vs -> vs = []) ssig)
                      ~on_press:(fun _ ->
                        close_all ();
                        apply (Signal.get_state sel_values)) [] ] ]
              | _ -> [])
            @ (if footer=[] then [] else [column ~gap:4 ~margin_top:4 footer])))
    in
    let wrap =
      if wrap_cls = "" then select_col
      else
        column ~key:("vpsel-w" ^ string_of_int id) ~style_class:wrap_cls
          ((match extra with
            | Some f -> (match f () with Some e -> [ e ] | None -> [])
            | None -> [])
           @ [ select_col ])
    in
    let role, padding, cls = match surface with
      | `menu -> `menu, 4, "ui__dropdown-menu-content"
      | `popover -> `dialog, 0, "ui__popover-content" in
    (anchored_popover ~key:("vpsel-p" ^ string_of_int id) ~role ~padding
      ~id:("vpsel-p" ^ string_of_int id) ~anchor:(Target anchor_target) ~align_end ~card:true
      ?max_height_viewport:(if fit_results then Some 0.75 else None)
      ~cls:(cls ^ " " ^ wrap_cls)
      ~on_dismiss:(fun _ -> close_entry id)
      [ wrap ]))
  in
  if not toggled_closed then ignore (push ~anchor:anchor_target view)

let show_code_language_picker_with ~prefer_exact_match ~anchor ~languages ~on_choose =
  let items = List.map (fun name ->
    {si_label = name; si_value = name; si_extra = None}) languages in
  show_select ~prefer_exact_match ~anchor ~items:(fixed_items items)
    ~placeholder:(I.t "editor/code-language-placeholder")
    ~wrap_cls:"ls-code-lang-picker"
    ~on_chosen:(fun item _ _ -> on_choose item.si_value) ()

let show_code_language_picker = show_code_language_picker_with ~prefer_exact_match:false
let show_native_code_language_picker = show_code_language_picker_with ~prefer_exact_match:true

(* ---------- custom caller-supplied content ---------- *)

(* escape hatch for callers that own their own content (filter pickers,
   rename boxes): renders [content] inside a caller-anchored popover so
   placement/dismissal stay consistent with the menu path. *)
let show_custom ~(anchor : U.el) ?(align_end = false) ?owner_scope ?(toggle = false) ~cls (content : t) =
  let anchor_target = anchor_identifier anchor in
  let toggled_closed = toggle && close_if_anchor_open anchor_target in
  if not toggled_closed then close_all ();
  let id = !next_id + 1 in
  if not toggled_closed then begin
    ignore
      (push ~anchor:anchor_target
         (Lui_elements.scoped (fun _ ->
           (anchored_popover ~key:(Printf.sprintf "vp-c-%d" id)
             ~id:(Printf.sprintf "vp-c-%d" id) ~anchor:(Target anchor_target) ~align_end ~cls ~card:true
             ~on_dismiss:(fun _ -> close_entry id)
             [ content ]))));
    Option.iter (fun scope ->
      Signal.on_dispose scope (fun () ->
        ignore (U.timers_timeout (fun () ->
          if List.exists (fun popup -> popup.p_id = id) !open_popups then
            close_entry id) 0))) owner_scope
  end

(* ---------- the mounted stack ----------

   Mounted inside .cp__overlays by both chromes; renders each open
   entry's view. keyed keeps one stable subtree per popup id so a
   sibling opening/closing never remounts an open menu's state. *)
let layer : t =
 Lui_elements.scoped (fun context ->
  (keyed ~source:(stack_signal context.Lui_ui.ui_scheduler) ~key:(fun p -> p.p_id)
    ~cmp:Int.compare ~mount:(fun p_s -> (get p_s).p_view)))
