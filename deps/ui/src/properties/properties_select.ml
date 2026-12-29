(* .cp__select widget — the autocomplete select used by the property
   picker, type picker, class picker and value pickers, rendered as
   cross-platform LUI components: a text field over a scrollable menu
   item list (same input-on-top / results-below structure as web
   master's .cp__select).

   Keyboard: unmodified Up/Down move selection while input focus stays
   in place; Enter picks that result. Escape is owned by the popup. *)

open Promise_ext
open Lui_elements

type item =
  { it_title : string
  ; it_key : string option
  ; it_tip : string (* ident / sublabel *)
  ; it_icon : string (* tabler icon before the title, "" = none *)
  ; it_detail : string
  ; it_new : bool (* renders via the "New option:" affordance *)
  ; it_checked : bool
  ; it_has_header : bool
  ; it_strong : bool (* title leaf is <strong> (cljs property select) *)
  ; on_choose : unit -> unit
  }

type presentation = Standard | Node_picker | Property_name

let item ?key ?(tip = "") ?(icon = "") ?(detail = "") ?(strong = false) ?(checked = false)
    ?(has_header = false) title on_choose =
  { it_title = title; it_key = key; it_tip = tip; it_icon = icon; it_detail = detail
  ; it_new = false; it_strong = strong; it_checked = checked; it_has_header = has_header; on_choose
  }

let matches needle =
  let n = String.lowercase_ascii (String.trim needle) in
  let nl = String.length n in
  let lowercase_ascii c =
    if c >= 'A' && c <= 'Z' then Char.chr (Char.code c + 32) else c
  in
  let rec region_matches hay start index =
    index >= nl
    || (lowercase_ascii hay.[start + index] = n.[index]
        && region_matches hay start (index + 1))
  in
  let rec scan hay hl i =
    i + nl <= hl && (region_matches hay i 0 || scan hay hl (i + 1))
  in
  fun item ->
    if n = "" then true
    else
      let hay = item.it_title in
      let hl = String.length hay in
      nl <= hl && scan hay hl 0

let result_limit = 100

let visible_items_with_selection ?(multiple_choices = false) ?(selected_keys = [])
    ?(stable_selection = false) ~items ~filter ~searched ~new_option ~new_case_sensitive () =
  let query = String.trim filter in
  let base =
    match searched with
    | Some found -> List.take result_limit found
    | None -> Fuzzy.fuzzy_search ~extract:(fun it -> it.it_title) ~limit:result_limit items query
  in
  let base =
    if multiple_choices && query <> "" && not stable_selection then
      let selected, unselected =
        List.partition
          (fun it -> Option.fold ~none:false ~some:(fun key -> List.mem key selected_keys) it.it_key)
          base
      in
      selected @ unselected
    else base
  in
  let exact =
    List.exists (fun it ->
      if new_case_sensitive then it.it_title = query
      else String.lowercase_ascii it.it_title = String.lowercase_ascii query) base
  in
  match new_option with
  | Some on_new when query <> "" && not exact ->
      let fresh =
        { it_title = query; it_key = Some "__new__"; it_tip = ""; it_icon = ""; it_detail = ""
        ; it_strong = false; it_checked = false; it_has_header = false; it_new = true
        ; on_choose = (fun () -> on_new query)
        }
      in
      (* Literal matches lead; a new choice precedes sparse-only matches. *)
      (match base with
       | first :: rest when List.exists (matches query) base -> first :: fresh :: rest
       | _ -> fresh :: base)
  | _ -> base

let visible_items ~items ~filter ~searched ~new_option ~new_case_sensitive =
  visible_items_with_selection ~items ~filter ~searched ~new_option ~new_case_sensitive ()

(* Selection changes retain rows; queries replace their contents.
   [searching]/[search_failed] describe the in-flight remote query so the
   list can show pending and retry states instead of a premature
   no-result. *)
type sel_state =
  { q : string
  ; searched : item list option
  ; active : int
  ; scroll_token : int
  ; searching : bool
  ; search_failed : bool
  }

(* Builds the select as a [t]: text_field over a scrollable list of
   menu_items. Mounted inside the property dialog card or an anchored
   dropdown_menu.

   [items] is the static choice list; [~items_st] supplies a live one
   for fetch-backed pickers (the positional list is ignored then).
   [~extra_items] appends caller-owned rows — e.g. entities created
   while the picker is open — without remounting it. [~loading]/[~failed]
   report the items fetch itself; [~on_retry] re-runs it. [~mixed_keys]
   marks keys selected on only some batch targets so their checkbox
   renders indeterminate. [~search_delay_ms] debounces [on_search]
   dispatches (master library uses 200ms); every input retires the
   previous ticket so stale replies never commit. [~stable_selection]
   keeps search rank fixed and uses a single keyboard-navigable listbox
   with visual checks instead of focusable child checkboxes. *)
let view ~placeholder ?(compact = false) ?(presentation = Standard)
    ?(clear_input_on_choice = false) ?(multiple_choices = false)
    ?(stable_selection = false) ?on_list_escape ?(results_max_height = 250)
    ?input_id ?on_search_results ?(result_label = I18n.result_count)
    ?(show_empty_result = true) ?(new_case_sensitive = false)
    ?(search_delay_ms = 0) ?new_option ?validate_new ?empty_result_text
    ?selected_keys ?mixed_keys
    ?extra_items ?items_st ?loading ?failed ?on_retry ?(on_enter_text = None)
    ?on_load_more ?(on_search = None) items : t =
 Lui_elements.scoped (fun context ->
  let sched = context.Lui_ui.ui_scheduler in
  let node_picker = presentation = Node_picker in
  let property_name = presentation = Property_name in
  let st = Signal.state sched
      { q = ""; searched = None; active = 0; scroll_token = 0;
        searching = false; search_failed = false } in
  (* The input owns keyboard focus while arrows move the active option. *)
  let list_id =
    if stable_selection && multiple_choices then Some ("select-" ^ Ui_services.env_random_uuid ())
    else None in
  let compact_row_height =
    if stable_selection && Ui_services.dom_viewport_width () <= 600. then 44 else 32 in
  let option_id id index = id ^ "-" ^ string_of_int index in
  let request = Ui_effect.request () in
  let pending_submit = ref None in
  let expanded = ref false in
  let items_sig =
    match items_st with Some s -> s | None -> Signal.constant sched items
  in
  let extra_sig =
    match extra_items with Some s -> s | None -> Signal.constant sched []
  in
  let loading_sig =
    match loading with Some s -> s | None -> Signal.constant sched false
  in
  let failed_sig =
    match failed with Some s -> s | None -> Signal.constant sched false
  in
  let mixed_sig =
    match mixed_keys with Some s -> s | None -> Signal.constant sched []
  in
  let base_items () =
    let items = Signal.get items_sig in
    (* caller-owned rows (freshly created entities) yield to a base row
       carrying the same key so a re-created existing entity cannot
       render twice *)
    items
    @ List.filter
        (fun extra ->
          match extra.it_key with
          | None -> true
          | Some key ->
              not (List.exists
                     (fun item -> item.it_key = Some key) items))
        (Signal.get extra_sig)
  in
  let node_results_max_height () =
    (* cljs .property-select .item-results-wrap: calc(75vh - 64px - 150px)
       inside a py-1 wrapper; the list carries that 8px padding itself *)
    max 0 (int_of_float (0.75 *. Ui_services.dom_viewport_height () -. 206.))
  in
  let highlight_background =
    "var(--lx-gray-04, var(--ls-menu-hover-color, hsl(var(--secondary))))"
  in
  let selected_keys_signal =
    match selected_keys with
    | Some keys -> keys
    | None -> Signal.value (Signal.state sched [])
  in
  let current_selected_keys () =
    if multiple_choices then Signal.get selected_keys_signal else []
  in
  let usable state =
    not (state.searching || state.search_failed
         || Signal.get loading_sig || Signal.get failed_sig)
  in
  let new_error state =
    match validate_new with
    | Some validate when String.trim state.q <> "" -> validate (String.trim state.q)
    | _ -> None
  in
  let available_new_option state =
    match new_error state with Some _ -> None | None -> new_option
  in
  let visible () =
    let s = Runtime.signal_get st in
    visible_items_with_selection ~multiple_choices ~stable_selection
      ~selected_keys:(current_selected_keys ())
      ~items:(base_items ()) ~filter:s.q ~searched:s.searched
      ~new_option:(if usable s then available_new_option s else None) ~new_case_sensitive ()
  in
  let choose on_choose =
    let state = Runtime.signal_get st in
    if usable state then begin
      if clear_input_on_choice then (
        ignore (Ui_effect.issue request);
        let keep_page = !expanded && state.q = "" && Option.is_some state.searched in
        expanded := keep_page;
        Runtime.signal_set st
          { q = ""; searched = (if keep_page then state.searched else None);
            active = (if node_picker && multiple_choices then state.active else 0);
            scroll_token = state.scroll_token + 1;
            searching = false; search_failed = false });
      on_choose ()
    end
  in
  let pick () =
    let state = Runtime.signal_get st in
    if state.searching then pending_submit := Some state.q
    else match visible () with
    | [] ->
        (match on_enter_text, String.trim state.q with
         | Some submit, query when query <> "" -> choose (fun () -> submit query)
         | _ -> ())
    | first :: _ as items ->
        let item = Option.value (List.nth_opt items state.active) ~default:first in
        choose item.on_choose
  in
  let select index =
    let s = Runtime.signal_get st in
    if s.active <> index then Runtime.signal_set st { s with active = index }
  in
  let request_more () =
    let state = Runtime.signal_get st in
    match on_load_more with
    | Some load when not !expanded && usable state && List.length (visible ()) >= 20 ->
        expanded := true;
        let ticket = Ui_effect.issue request in
        let current () =
          Ui_effect.alive context.Lui_ui.ui_scope && Ui_effect.is_current request ticket in
        ignore ((let* results = load state.q in
          (if current () then begin
             (* Retain the visible prefix even when a larger query ranks
                additional matches ahead of the current selection. *)
             let prefix = List.filter (fun row -> not row.it_new) (visible ()) in
             let additional = List.filter (fun row ->
               not (List.exists (fun old -> old.it_key = row.it_key) prefix)) results in
             Runtime.signal_set st
               { (Runtime.signal_get st) with searched = Some (prefix @ additional) }
           end);
          Js.Promise.resolve ())
          |> Js.Promise.catch (fun _ ->
               if current () then expanded := false;
               Js.Promise.resolve ()))
    | _ -> ()
  in
  let jump index =
    let state = Runtime.signal_get st in
    Runtime.signal_set st { state with active = index; scroll_token = state.scroll_token + 1 }
  in
  let navigate direction =
    let count = List.length (visible ()) in
    if count > 0 then begin
      let s = Runtime.signal_get st in
      if direction > 0 && s.active >= count - 3 then request_more ();
      jump ((s.active + direction + count) mod count)
    end
  in
  (* Latest-wins query dispatch: the input issues a ticket up front so a
     pending debounce and any in-flight reply are both retired by the next
     keystroke; only the current ticket may mark results or clear the
     pending flag. *)
  let run_search q ticket =
    match on_search with
    | None -> ()
    | Some search ->
        let scope = context.Lui_ui.ui_scope in
        ignore
          ((let* found = search q in
            if Ui_effect.alive scope && Ui_effect.is_current request ticket then begin
               let state = Runtime.signal_get st in
               Runtime.signal_set st
                 { state with
                   (* an empty query keeps the live item list — committing
                      searched results here would hide ~extra_items *)
                   searched = (if String.trim q = "" then None else Some found);
                   active = 0; searching = false; search_failed = false;
                   scroll_token = state.scroll_token + 1 };
               Option.iter (fun update -> update (visible ())) on_search_results;
               (* Enter pressed while the query was in flight picks the
                  top result once it lands *)
               (match !pending_submit with
                | Some submitted when submitted = q ->
                    (pending_submit := None; pick ())
                | _ -> ())
             end;
             Js.Promise.resolve ())
           |> Js.Promise.catch (fun _ ->
                (if Ui_effect.alive scope && Ui_effect.is_current request ticket then begin
                   pending_submit := None;
                   let state = Runtime.signal_get st in
                   Runtime.signal_set st
                     { state with searching = false; search_failed = true;
                       searched = (if stable_selection then Some [] else state.searched) };
                   Option.iter (fun update -> update []) on_search_results
                 end);
                Js.Promise.resolve ()))
  in
  let schedule_search q =
    match on_search with
    | None -> ()
    | Some _ ->
        let ticket = Ui_effect.issue request in
        let scope = context.Lui_ui.ui_scope in
        Runtime.signal_set st
          { (Runtime.signal_get st) with searching = true; search_failed = false };
        let dispatch () =
          if Ui_effect.alive scope && Ui_effect.is_current request ticket then
            run_search q ticket
        in
        if search_delay_ms > 0 then
          ignore (Ui_effect.timeout ~scope search_delay_ms dispatch)
        else dispatch ()
  in
  let retry_search () = schedule_search (Runtime.signal_get st).q in
  let stable_option ~id ~key ~index ~actionable it title =
    let is_checked selected = Option.exists (fun k -> List.mem k selected) it.it_key in
    let detail = it.it_detail in
    let accessibility_label =
      if detail = "" then title else title ^ ", " ^ detail
    in
    Ui_parts.string_prop Lui_protocol.AccessibilityLabel
      ~value:accessibility_label
      (Ui_components.with_props
         [Ui_components.Prop.hover_background highlight_background;
          Ui_components.Prop.hover_foreground "var(--ls-secondary-text-color, hsl(var(--popover-foreground)))"]
         (list_item ~key ~disabled:(not actionable)
            ~accessibility_identifier:(option_id id index)
            ~min_height:compact_row_height ~corner_radius:4
            ~padding_horizontal:8 ~padding_vertical:4
            ~selected:(reactive is_checked selected_keys_signal)
            ~data_attrs:(reactive (fun state selected ->
              ("tabindex", "-1")
              :: ("role", "option")
              :: ("aria-selected", string_of_bool (is_checked selected))
              :: (if state.active = index then ["data-highlighted", ""] else []))
              (Signal.value st) selected_keys_signal)
            ~background:(reactive (fun state ->
              if state.active = index then highlight_background else "transparent")
              (Signal.value st))
            ~foreground:(reactive (fun state ->
              if state.active = index then
                "var(--ls-secondary-text-color, hsl(var(--popover-foreground)))"
              else "hsl(var(--popover-foreground) / 0.75)") (Signal.value st))
            ~on_press:(fun _ ->
              select index;
              (* A pointer click initially focuses the option button. Keep arrow
                 navigation on the single listbox focus target. *)
              Option.iter (fun el -> el.Ui_services.focus ()) (Ui_services.dom_by_id id);
              choose it.on_choose)
            [ (* Keyboard scrolling can move an option under a stationary
                 pointer. Only pointer movement should override the active row. *)
              row ~gap:8 ~cross:`center ~grow:1. ~min_width:0
                ~on_pointer_move:(fun _ -> select index)
                [ row ~key:"checked" ~width:16 ~height:16
                    ~main:`center ~cross:`center ~shrink:0.
                    ~corner_radius:4 ~border_width:1
                    ~border_color:"var(--lx-checkbox-border)"
                    [ if_ ~test:(reactive is_checked selected_keys_signal)
                        (icon ~key:"check" ~name:(`app "check")
                           ~point_size:12 ~foreground:"hsl(var(--primary))" []) ]
                ; column ~key:"label-wrap" ~grow:1. ~min_width:0
                    ~cross:`stretch ~gap:0
                    ([ text ~key:"label" ~value:title ~min_width:0
                         ~white_space:`normal ~line_clamp:2
                         ~text_overflow:`ellipsis ~overflow:`hidden [] ]
                     @ (if detail = "" then [] else
                       [ text ~key:"detail" ~value:detail ~min_width:0
                           ~font_size:"12px" ~line_height:"16px"
                           ~foreground:"var(--ls-secondary-text-color, hsl(var(--popover-foreground) / 0.6))"
                           ~white_space:`nowrap ~text_overflow:`ellipsis
                           ~overflow:`hidden [] ])) ] ]))
  in
  let render_list s selected_key_values items_now extras_now loading_now failed_now =
         let actionable = usable s in
         let vis =
           visible_items_with_selection ~multiple_choices ~stable_selection
             ~selected_keys:selected_key_values
             ~items:(items_now @ extras_now) ~filter:s.q ~searched:s.searched
             ~new_option:(if actionable then available_new_option s else None) ~new_case_sensitive ()
         in
         let invalid_new = new_error s in
         let titles = Array.of_list (List.map (fun it -> Option.value it.it_key ~default:it.it_title) vis) in
         let counts = Hashtbl.create (Array.length titles) in
         Array.iter (fun title -> Hashtbl.replace counts title
           (1 + Option.value (Hashtbl.find_opt counts title) ~default:0)) titles;
         let item_key index =
           let title = titles.(index) in
           if Hashtbl.find counts title = 1 then title
           else title ^ "-option-" ^ string_of_int index
         in
         let style_result_list result_list =
           match list_id with
           | Some id ->
               let on_navigation_key (event : navigation_key) =
                 match event.key with
                 | "ArrowUp" -> navigate (-1)
                 | "ArrowDown" -> navigate 1
                 | "Home" when vis <> [] -> jump 0
                 | "End" when vis <> [] -> jump (List.length vis - 1)
                 | "Enter" | " " -> pick ()
                 | "Escape" -> Option.iter (fun close -> close ()) on_list_escape
                 | _ -> () in
               box ~accessibility_identifier:id ~on_navigation_key
                 ~data_attrs:(reactive (fun state ->
                   ["role", "listbox"; "aria-label", placeholder; "aria-multiselectable", "true";
                    "tabindex", (if actionable && vis <> [] then "0" else "-1")]
                   @ if actionable && vis <> [] then
                       ["aria-activedescendant", option_id id state.active] else [])
                   (Signal.value st))
                 [result_list]
           | None when node_picker ->
             Ui_components.with_props
               ([Ui_components.Prop.max_height (node_results_max_height ())]
                @ if vis = [] then [] else [Ui_components.Prop.padding_vertical 4])
               result_list
           | None -> result_list
         in
         let pending = s.searching || loading_now in
         let failed_now = s.search_failed || failed_now in
         let status_row =
           if failed_now then
             let retry = if s.search_failed then Some retry_search else on_retry in
             Some
               (row ~key:"select-error" ~gap:8 ~cross:`center
                  ~padding_horizontal:8 ~padding_vertical:4
                  ([ text ~grow:1. ~min_width:0
                      ~value:(I18n.t "search/select-error")
                      ~foreground:"hsl(var(--destructive, #b91c1c))" [] ]
                  @ (match retry with
                     | Some retry ->
                         [ Ui_components.button ~size:`sm ~variant:`ghost
                             ~text:(I18n.t "ui/retry")
                             ~on_press:(fun _ -> retry ()) [] ]
                     | None -> [])))
           else if pending then
             Some
               (text ~key:"select-loading" ~value:(I18n.t "ui/loading")
                  ~foreground:"var(--ls-secondary-text-color, hsl(var(--foreground) / 0.6))"
                  ~padding_horizontal:8 ~padding_vertical:4 [])
           else None
         in
         (* Bound the results viewport while retaining every option in
            its scrollable content. Empty results collapse the list;
            unmatched nonempty queries display the shared no-result message. *)
         column ~gap:0
           ((if compact && vis <> [] then [box ~height:4 []] else [])
            @ (match status_row with Some row -> [row] | None -> [])
            @ (match invalid_new with
               | Some message ->
                   [ text ~key:"select-new-error" ~value:message
                       ~foreground:"hsl(var(--destructive, #b91c1c))"
                       ~padding_horizontal:8 ~padding_vertical:4 [] ]
               | None -> [])
            @ (if show_empty_result && vis = [] && invalid_new = None
                   && not pending && not failed_now
                   && (String.trim s.q <> ""
                       || (Option.is_some empty_result_text && (items_now @ extras_now) = [])) then
               [ text ~key:"select-empty"
                   ~value:(match empty_result_text with
                     | Some value when String.trim s.q = "" -> value
                     | _ -> I18n.t "search/no-result")
                   [] ]
             else [])
            @ (if stable_selection && vis <> [] && actionable then
                 [text ~padding_horizontal:8 ~font_size:"12px"
                    ~data_attrs:["role", "status"]
                    ~foreground:"hsl(var(--muted-foreground))"
                    ~value:(result_label (List.length vis)) []]
               else [])
            @ [style_result_list
                 (list ?data_attrs:(Option.map (fun _ -> ["tabindex", "-1"]) list_id)
                   ~track_visible_range:(Option.is_some on_load_more)
                   ~on_visible_range:(function
                     | Range {last; _} when last >= Array.length titles - 2 -> request_more ()
                     | _ -> ())
                   ~scroll_target:(reactive (fun state ->
                     match List.nth_opt vis state.active with
                     | Some _ -> item_key state.active
                     | None -> "") (Signal.value st))
                   ~scroll_token:(reactive (fun state -> state.scroll_token) (Signal.value st))
                   ~scroll_anchor:`nearest
                   ?height:(if vis = [] then Some 0
                     else if compact then
                       let height = if stable_selection then
                         List.fold_left (fun h item ->
                           h + if item.it_detail = "" then compact_row_height else 48) 0 vis
                         else 32 * List.length vis in
                       Some (min results_max_height height)
                     else if node_picker then None
                     else Some 280)
                   (List.mapi
                     (fun index it ->
                       let title = if it.it_new then I18n.t1 "select/new-option" it.it_title else it.it_title in
                       let selected_marker =
                         if multiple_choices then []
                         else match selected_keys with
                           | Some keys ->
                               [ if_ ~test:(reactive (fun selected ->
                                   match it.it_key with
                                   | Some key -> List.mem key selected
                                   | None -> false) keys)
                                   (icon ~name:(`app "check") ~point_size:14 []) ]
                           | None -> if it.it_checked then
                               [icon ~name:(`app "check") ~point_size:14 []] else []
                       in
                       let check_slot =
                         if multiple_choices then []
                         else match selected_keys with
                           | Some _ ->
                               [ row ~width:16 ~height:16 ~margin_left:8 ~main:`center ~cross:`center selected_marker ]
                           | None -> selected_marker
                       in
                       (* Measure the title alongside the checkmark, not as
                          the list item's own text behind its children. *)
                       let custom_row = compact || node_picker in
                       let item_children =
                         if custom_row && not multiple_choices then
                           [ row ~gap:0 ~cross:`center ~grow:1.0 ~min_width:0
                               ((if it.it_icon = "" then [] else
                                   let slot = if property_name then 15 else 18 in
                                   let size = if it.it_icon = "x" && not property_name then 14 else slot in
                                   [ row ~width:slot ~margin_right:4 ~main:`center ~cross:`center
                                       [ Icons.icon ~size:(float size) it.it_icon ] ])
                                @ [ text ~value:title ~grow:1.0 ~min_width:0
                                      ~white_space:(if node_picker then `pre_wrap
                                        else if property_name || compact then `nowrap else `normal)
                                      ?overflow:(if node_picker then None else Some `hidden)
                                      ?text_overflow:(if node_picker then None else Some `ellipsis) [] ]
                                @ (if it.it_detail = "" then [] else
                                    [ Ui_components.with_props [Ui_components.Prop.margin_left 8]
                                        (text ~value:it.it_detail ~font_size:"12px"
                                          ~foreground:"var(--ls-secondary-text-color, hsl(var(--popover-foreground) / 0.6))"
                                          []) ])
                                @ check_slot) ]
                         else check_slot
                       in
                       let item_view =
                         match list_id with
                         | Some id -> stable_option ~id ~key:(item_key index) ~index ~actionable it title
                         | None when multiple_choices ->
                           let row_height =
                             if node_picker then (if it.it_has_header then 36 else 32)
                             else 32
                           in
                           let choose_item () = choose it.on_choose in
                           Ui_components.with_props
                             [Ui_components.Prop.hover_background highlight_background;
                              Ui_components.Prop.hover_foreground "var(--ls-secondary-text-color, hsl(var(--popover-foreground)))"]
                             (list_item ~key:(item_key index) ~disabled:(not actionable)
                               ?height:(if node_picker then None else Some row_height)
                               ~min_height:row_height ~corner_radius:4
                               ~padding_horizontal:8 ~padding_vertical:4
                               ~background:(reactive (fun state ->
                                 if state.active = index then highlight_background else "transparent")
                                 (Signal.value st))
                               ~foreground:(reactive (fun state ->
                                 if state.active = index then
                                   "var(--ls-secondary-text-color, hsl(var(--popover-foreground)))"
                                 else "hsl(var(--popover-foreground) / 0.75)") (Signal.value st))
                               ~on_pointer_enter:(fun _ -> select index)
                               ~on_press:(fun _ -> choose_item ())
                               [ row ~gap:4 ~cross:`center ~grow:1. ~min_width:0
                                   [ Ui_components.with_props
                                       [Ui_components.Prop.indicator_border_color "var(--lx-checkbox-border)";
                                        Ui_components.Prop.checked_indicator_border_color "hsl(var(--border))"]
                                       (Lui_elements.checkbox ~key:"checked"
                                         ~width:16 ~height:16
                                         ~label:title ~disabled:(not actionable)
                                         ~checked:(reactive (fun selected ->
                                           match it.it_key with
                                           | Some key -> List.mem key selected
                                           | None -> false) selected_keys_signal)
                                         ~indeterminate:(reactive (fun mixed ->
                                           match it.it_key with
                                           | Some key -> List.mem key mixed
                                           | None -> false) mixed_sig)
                                         ~on_toggle:(fun _ -> choose_item ()) [])
                                   ; text ~key:"label" ~value:title ~grow:1. ~min_width:0
                                       ~white_space:(if node_picker then `pre_wrap else `nowrap)
                                       ?text_overflow:(if node_picker then None else Some `ellipsis) [] ] ])
                         | None ->
                           Ui_components.with_props
                             [Ui_components.Prop.hover_background highlight_background;
                              Ui_components.Prop.hover_foreground "var(--ls-secondary-text-color, hsl(var(--popover-foreground)))"]
                             (list_item ~key:(item_key index) ~disabled:(not actionable)
                           ~data_attrs:(reactive (fun state ->
                             if state.active = index then ["data-highlighted", ""] else [])
                             (Signal.value st))
                           ?height:(if compact && not node_picker then Some 32 else None)
                           ?min_height:(if node_picker then Some 36 else if compact then Some 32 else None)
                           ?padding_horizontal:(if node_picker then Some 8 else if compact then Some 8 else None)
                           ?padding_vertical:(if node_picker then Some 8 else if compact then Some 4 else None)
                           ?corner_radius:(if compact then Some 4 else None)
                           ~background:(reactive (fun state ->
                             if state.active = index then highlight_background else "transparent")
                             (Signal.value st))
                           ~foreground:(reactive (fun state ->
                             if state.active = index then
                               "var(--ls-secondary-text-color, hsl(var(--popover-foreground)))"
                             else if property_name then "hsl(var(--popover-foreground))"
                             else "hsl(var(--popover-foreground) / 0.75)") (Signal.value st))
                           ?label:(if node_picker then Some title else None)
                           ?text:(if custom_row then None else Some title)
                           ?icon:(if custom_row || it.it_icon="" then None else Some (Icons.name_ref it.it_icon))
                           ~on_pointer_enter:(fun _ -> select index) ~on_press:(fun _ -> choose it.on_choose)
                           item_children)
                       in
                       (* The web list is a capped flex column: scroll its
                          content instead of shrinking rows to their minima. *)
                       if node_picker then column ~key:(item_key index) ~shrink:0. [item_view]
                       else item_view)
                     vis))]
            @ (if compact && vis <> [] then [box ~height:4 []] else []))
  in
  let list_view =
    if multiple_choices && not stable_selection then
      reactive
        ~equal:(fun (a, ka, ia, ea, la, fa) (b, kb, ib, eb, lb, fb) ->
          a.q = b.q && a.searched == b.searched
          && a.searching = b.searching && a.search_failed = b.search_failed
          && (String.trim a.q = "" || ka = kb)
          && ia == ib && ea == eb && la = lb && fa = fb)
        (fun s keys items_now extras_now loading_now failed_now ->
          render_list s keys items_now extras_now loading_now failed_now)
        (Signal.value st) selected_keys_signal items_sig extra_sig
        loading_sig failed_sig
    else
      reactive
        ~equal:(fun (a, ia, ea, la, fa) (b, ib, eb, lb, fb) ->
          a.q = b.q && a.searched == b.searched
          && a.searching = b.searching && a.search_failed = b.search_failed
          && ia == ib && ea == eb && la = lb && fa = fb)
        (fun s items_now extras_now loading_now failed_now ->
          render_list s [] items_now extras_now loading_now failed_now)
        (Signal.value st) items_sig extra_sig loading_sig failed_sig
  in
  (Ui_components.with_props
     (if compact || node_picker then
        [Ui_components.Prop.font_size "14px";Ui_components.Prop.line_height "20px"]
      else [])
   (column ~gap:(if compact || node_picker then 0 else 2)
     ~style_class:(if compact then "ls-property-select-compact" else "")
     [ Ui_components.with_props
         (if compact || node_picker then [Ui_components.Prop.background "transparent";
           Ui_components.Prop.border_width 0; Ui_components.Prop.corner_radius 0;
           Ui_components.Prop.foreground "hsl(var(--foreground))";
           Ui_components.Prop.focus_shadow "none"] else [])
       (Ui_components.text_field ~placeholder ~autofocus:true ?accessibility_identifier:input_id
         ~data_attrs:(reactive (fun state ->
           match list_id with
           | None -> []
           | Some id ->
             let expanded = not state.search_failed &&
               match state.searched with
               | Some results -> results <> []
               | None -> items <> [] in
             ["role", "combobox"; "aria-autocomplete", "list"; "aria-label", placeholder;
              "aria-controls", id; "aria-expanded", string_of_bool expanded]
             @ if expanded && not state.searching then
                 ["aria-activedescendant", option_id id state.active]
               else []) (Signal.value st))
         ~text:(reactive (fun state -> state.q) (Signal.value st))
         ?height:(if compact || node_picker then Some 32 else None)
         ?min_width:(if compact then Some 0 else None)
         ?padding:(if compact || node_picker then Some 6 else None)
         ?style_class:(if compact then Some "ls-property-select-input" else None)
         ~on_input:(fun ev ->
           match ev with
           | q ->
               pending_submit := None;
               expanded := false;
               let state = Runtime.signal_get st in
               (* Keep the previous remote results on screen while the new
                  query is pending; an empty query falls back to the local
                  item list immediately. *)
               Runtime.signal_set st
                 { state with q; active = 0; search_failed = false;
                   searched = (if String.trim q = "" then None else state.searched) };
               if String.trim q = "" then Option.iter (fun update -> update []) on_search_results;
               schedule_search q)
         ~on_navigate:(function
           | Previous -> navigate (-1)
           | Next -> navigate 1
           | _ -> ())
         ~on_submit:(fun _ -> pick ())
         [])
     ; list_view
     ])))
