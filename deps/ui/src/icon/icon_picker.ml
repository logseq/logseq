(* Icon picker popup — mirrors cljs icon.cljs icon-search + icon.css
   (top tab-band layout):
   .cp__emoji-icon-picker[data-keep-selection]
     > .ft  (absolute top, 40px) All | Emojis | Icons + color picker + del
     > .hd  (absolute, top 38px) search + clear
     > .bd  scroll body (padding-top 96px)

   All tab = "Frequently used" (when storage has items) + "Emojis (N)"
   first-32 + "Icons (M)" first-48 pane-sections. Tabler icon names are
   enumerated from the loaded tabler-icons.min.css selectors — the font
   already ships every glyph, so `ti ti-<name>` renders them all.

   Rendering is a LUI view; the imperative `open_picker*` entries keep
   their signatures — they measure the anchor element's rect, push a
   positioned `popover` onto Properties_state's view-overlay stack (the
   layer registration declarative overlays share) and return a close
   handle. *)

open Lui_elements
module P = Lui_protocol
module I = I18n
module S = Properties_state

type choice = Emoji of string | Tabler of (string * string option) | Remove
type tab = Tab_all | Tab_emoji | Tab_icon

let icon_el = Node_icon_view.el

let page_icon_el ?(size = 16.) page =
  let value = Option.value (Model.page_node_icon page) ~default:(Node_icon.tabler "file") in
  Ui_components.with_props [Ui_components.Prop.margin_right 0] (icon_el ~size value)

(* cljs ui__button base + variant classes (shui/button); the small
   28px outline-button chrome rides the typed props *)
let btn_base = "ui__button"

let btn_outline_sm = btn_base ^ " as-outline"

(* ---------- tabler icon names ---------- *)

(* cljs get-tabler-icons enumerates @tabler/icons-react exports in order
   and csk-prettifies them into display names ("Abacus Off"); the table
   is generated once into the shared library. *)
let icon_items () = Array.to_list (Icon_picker_names.items ())

(* cljs icon-cp strips spaces from the display name to form the id/title:
   "A B 2" -> "AB2" *)
let icon_id display =
  String.concat "" (String.split_on_char ' ' display)

let rec take n xs =
  match n, xs with
  | 0, _ | _, [] -> []
  | n, x :: tl -> x :: take (n - 1) tl

let prepared_icon_items = lazy (
  Array.map
    (fun ((display, _name) as item) -> (item, Fuzzy.prepare display))
    (Icon_picker_names.items ()))

(* cljs search-tabler-icons: fuzzy-search over the display names. The
   normalized haystacks are stable picker inventory data; computing them
   for every keystroke blocked typing in the native host. *)
let search_icons q =
  let query = Fuzzy.prepare q in
  Array.to_list (Lazy.force prepared_icon_items)
  |> List.filter_map (fun ((_, prepared) as entry) ->
         let score = Fuzzy.score_prepared query prepared in
         if score > 0.0 then Some (entry, score) else None)
  |> List.stable_sort (fun (_, a) (_, b) -> Float.compare b a)
  |> (fun xs ->
       let rec take_matches n = function
         | [] -> []
         | ((item, _), _) :: tl when n > 0 -> item :: take_matches (n - 1) tl
         | _ -> []
       in
       take_matches 100 xs)

(* ---------- frequently used (storage :ui/ls-icons-used) ---------- *)

let used_items () : (string * string * string) list =
  (* (type, id, name) *)
  match Ui_services.storage_get "ls-icons-used" with
  | None -> []
  | Some s -> (
      try
        match Edn.parse s with
        | Wire.List xs | Wire.Array xs | Wire.Set xs ->
            List.filter_map
              (fun w ->
                match w with
                | Wire.Map kvs ->
                    let get kw =
                      List.find_map
                        (fun (k, v) ->
                          match k with
                          | Wire.Keyword k' | Wire.String k' when k' = kw ->
                              Some v
                          | _ -> None)
                        kvs
                    in
                    (match get "type", get "id" with
                     | Some t, Some i -> (
                         match Wire.as_keyword t, Wire.as_string i with
                         | Some t', Some i' ->
                             Some
                               ( t', i'
                               , Option.value ~default:i'
                                   (Option.bind (get "name") Wire.as_string) )
                         | _ -> None)
                     | _ -> None)
                | _ -> None)
              xs
        | _ -> []
      with _ -> [])

let add_used_item (typ, id, name) =
  let items =
    (typ, id, name)
    :: take 24
         (List.filter (fun (t, i, _) -> not (t = typ && i = id)) (used_items ()))
  in
  Ui_services.storage_set "ls-icons-used"
    (Edn.to_string
       (Wire.List
          (List.map
             (fun (t, i, n) ->
               Wire.Map
                 [ (Wire.Keyword "type", Wire.Keyword t)
                 ; (Wire.Keyword "id", Wire.String i)
                 ; (Wire.Keyword "name", Wire.String n) ])
             items)))

let emoji_names = lazy (Emoji_mart.all_emojis ())

let remember_emoji id =
  let name = Option.value ~default:id (List.assoc_opt id (Lazy.force emoji_names)) in
  add_used_item ("emoji", id, name)

let recent_emojis () =
  used_items ()
  |> List.filter_map (function
       | "emoji", id, name when Emoji_mart.emoji_id_valid id -> Some (id, name)
       | _ -> None)

let suggested_emoji_ids () =
  let recent = List.map fst (recent_emojis ()) in
  let defaults =
    [ "smile"; "+1"; "heart"; "tada"; "rocket"; "fire"; "eyes"; "white_check_mark" ]
  in
  recent @ List.filter (fun id -> not (List.mem id recent)) defaults

let preset_color () = Ui_services.storage_get "ls-icon-color-preset"

(* ---------- picker ---------- *)

type item =
  | Emoji_item of string * string
  | Tabler_item of string * string (* display name, kebab svg name *)

let rec chunks n xs =
  match xs with
  | [] -> []
  | _ -> (
      let rec split acc i rest =
        match i, rest with
        | 0, _ | _, [] -> (List.rev acc, rest)
        | _, x :: tl -> split (x :: acc) (i - 1) tl
      in
      match split [] n xs with
      | row, rest -> row :: chunks n rest)

let emoji_items entries = List.map (fun (id, name) -> Emoji_item (id, name)) entries
let tabler_items entries = List.map (fun (display, name) -> Tabler_item (display, name)) entries

let cell_size = 36
let cell_gap = 4
let row_extent = cell_size + 2 * cell_gap
let row_padding = 8
let compact_row_padding = 2
let picker_width = 380
let header_height = 40

let columns_for_width width =
  max 1 ((width - 2 * row_padding + cell_gap) / (cell_size + cell_gap))

let emoji_inventory = lazy (emoji_items (Lazy.force emoji_names))
let tabler_inventory = lazy (tabler_items (Array.to_list (Icon_picker_names.items ())))

let tab_name = function
  | Tab_all -> "all"
  | Tab_emoji -> "emoji"
  | Tab_icon -> "icon"

let placeholder_of = function
  | Tab_all -> I.t "icon/search-all"
  | Tab_emoji -> I.t "icon/search-emojis"
  | Tab_icon -> I.t "icon/search-icons"

(* the picker's own state in one signal — q, tab, the async emoji search
   fill, the color preset and its popover, and a reset counter that
   remounts the search input to clear it *)
type pstate =
  { q : string
  ; tab : tab
  ; emoji_results : (string * string) list
  ; reset : int
  ; pal_open : bool
  ; cat_open : bool
  ; preset : string option
  }

let preset_colors =
  [ Some "#6e7b8b"; Some "#5e69d2"; Some "#00b5ed"; Some "#00b55b"
  ; Some "#f2be00"; Some "#e47a00"; Some "#f38e81"; Some "#fb434c"; None ]

let picker_view ~(del : bool) ~(emoji_only : bool)
    ~(on_chosen : choice -> unit) ~(close : unit -> unit) : t =
 Lui_elements.scoped (fun context ->
  let sched = context.Lui_ui.ui_scheduler in
  let columns = Signal.state sched (columns_for_width picker_width) in
  let measure_header (frame : frame) =
    (* Web reports transformed bounds during the opening zoom. The fixed
       header height gives the same scale as its width. *)
    if frame.height > 0. && frame.width > 0. then
      let width = frame.width *. float header_height /. frame.height in
      let count = columns_for_width (int_of_float width) in
      if count <> Signal.get_state columns then Runtime.signal_set columns count
  in
  let st =
    Signal.state sched
      { q = ""
      ; tab = (if emoji_only then Tab_emoji else Tab_all)
      ; emoji_results = []
      ; reset = 0
      ; pal_open = false
      ; cat_open = false
      ; preset = preset_color ()
      }
  in
  let sv = (Signal.value st) in
  let search_layout =
    Logseq_el.own context
      (Signal.map2 (fun s n -> s, n) sv (Signal.value columns))
  in
  (* async emoji search token — a stale fill must not clobber a newer
     query's results *)
  let gen = ref 0 in
  let alive = ref true in
  Signal.on_dispose context.Lui_ui.ui_scope (fun () -> alive := false; incr gen);
  let get () = Runtime.signal_get st in
  let update f = Runtime.signal_set st (f (get ())) in

  let chosen = ref false in
  let choose c =
    if not !alive || !chosen then () else (
    chosen := true;
    close ();
    (match c with
     | Emoji id -> remember_emoji id
     | Tabler (id, _) ->
         let display =
           match
             List.find_opt
               (fun (d, _) -> icon_id d = id)
               (icon_items ())
           with
           | Some (d, _) -> d
           | None -> id
         in
         add_used_item ("tabler-icon", id, display)
     | Remove -> ());
    on_chosen c)
  in

  let search_id = "icon-search-" ^ Properties_popup.next_key () in
  let cell_id (row, col) = Printf.sprintf "%s-%d-%d" search_id row col in
  let pick = function
    | Emoji_item (id, _) -> choose (Emoji id)
    | Tabler_item (display, _) -> choose (Tabler (icon_id display, (get ()).preset))
  in
  let item_btn cursor row col (it : item) : t =
    (* ls-emoji-cell is the regression test's icon-button locator; the
       .its/.icons-row button chrome moved to the typed props *)
    let cell ?font_size ?ff ~cls ~key ~label ~tooltip child : t =
      Ui_components.with_props
        ([ Ui_components.Prop.hover_background Ui_components.row_hover ]
         @ (match ff with
            | Some f -> [ Ui_components.Prop.font_family f ]
            | None -> [])
         @ (match font_size with
            | Some fz -> [ Ui_components.Prop.font_size fz ]
            | None -> []))
        (Ui_components.button ~text:"" ~key ~style_class:cls ~variant:`ghost ~width:cell_size ~height:cell_size
           ~accessibility_identifier:(cell_id (row, col))
           ~main:`center ~cross:`center ~text_alignment:`center ~gap:0
           ~background:(reactive (fun pos ->
             if pos = (row, col) then Ui_components.control_hover else "transparent") cursor)
           ~padding:0 ~corner_radius:9999 ~label ~tooltip ~on_press:(fun _ -> pick it)
           ~transition:"opacity 150ms"
           [ child ])
    in
    match it with
    | Emoji_item (id, name) ->
        cell ~font_size:"1.5rem" ~cls:"ls-emoji-preview" ~key:("e-" ^ id)
          ~label:name ~tooltip:name
          (* emoji keep their own color glyphs: the color preset only
             tints tabler icons, and the platform color-emoji font keeps
             them from rasterizing as tinted monochrome shapes *)
          ~ff:"Segoe UI Emoji, Apple Color Emoji, Noto Color Emoji"
          (Logseq_emoji.el ~name:id ())
    | Tabler_item (display, kebab) ->
        cell ~cls:"ls-emoji-cell" ~key:("t-" ^ icon_id display) ~label:display
          ~tooltip:(icon_id display)
          (* cljs ui/icon called with the display name: the ls-icon class
             keeps the spaces verbatim, the svg uses the kebab name *)
          (icon ~name:(Icons.name_ref kebab) ~point_size:24
             ~style_class:("ui__icon ti ls-icon-" ^ display) [])
  in

  (* Keep item data in the source, and construct cells only for the live
     viewport. Leaving rows release their scopes, tooltips and DOM nodes. *)
  let used_item_data () =
    used_items ()
    |> List.map (fun (typ, id, name) ->
      if typ = "emoji" then Emoji_item (id, name)
      else match List.find_opt (fun (display, _) -> icon_id display = id) (icon_items ()) with
      | Some (display, name) -> Tabler_item (display, name)
      | None -> Tabler_item (name, Icons.kebab name))
  in
  let render_row cursor count = function
    | `Heading (first, label) ->
      let compact = count <= 1 in
      box ~height:24 ~min_height:24 ~shrink:0.
        ~margin_left:(if compact then 0 else 8)
        ~margin_top:(if first then 2 else 8)
        ~padding_horizontal:(if compact then compact_row_padding else 4) ~style_class:"hd"
        [text ~as_:`Strong ~style_class:"ls-ep-section-title" ~value:label
          ~font_size:"0.75rem" ~line_height:"16px" ~font_weight:600 ~letter_spacing:0.3
          ~foreground:"hsl(var(--muted-foreground))" []]
    | `Cells (index, items) ->
      row ~gap:cell_gap ~height:cell_size ~min_height:cell_size ~min_width:0 ~shrink:0.
        ~padding_horizontal:(if count <= 1 then compact_row_padding else row_padding)
        (List.mapi (item_btn cursor index) items)
  in

  let pending_query = ref "" in
  let set_tab t =
    pending_query := "";
    gen := !gen + 1;
    update (fun s ->
        { s with tab = t; q = ""; emoji_results = []; reset = s.reset + 1
        ; pal_open = false })
    (* cat_open is not cleared here: set_tab also runs from the wide text
       tab row, where the compact strip is never open; the strip closes
       itself in the option's on_press before switching. *)
  in

  let search_debounce = Ui_services.timers_debounce 200 in
  let pending_gen = ref 0 in
  let run_search () =
    let g = !pending_gen in
    if !alive && g = !gen then begin
      let v = !pending_query in
      if (get ()).tab = Tab_icon then
        update (fun s -> { s with q = v; emoji_results = [] })
      else
        Emoji_mart.search v (fun entries ->
            if !alive && g = !gen then
              update (fun s -> { s with q = v; emoji_results = entries }))
    end
  in

  let on_input v =
    let v = String.trim v in
    pending_query := v;
    gen := !gen + 1;
    if v = "" then begin
      update (fun s -> { s with q = v; emoji_results = [] })
    end else begin
      (* cljs debounces the search state by 200ms. The input keeps its
         typed text locally; applying the query on every keystroke makes
         the native picker reconcile the whole result window while typing. *)
      pending_gen := !gen;
      search_debounce run_search
    end
  in

  let set_preset c =
    update (fun s -> { s with preset = c; pal_open = false });
    (match c with
     | Some c -> Ui_services.storage_set "ls-icon-color-preset" c
     | None -> Ui_services.storage_remove "ls-icon-color-preset")
  in

  let preset_btn c =
    let selected s = s.preset = c in
    Ui_parts.string_prop Lui_protocol.BorderColorValue
      ~value:(reactive (fun s ->
        if selected s then Ui_theme.Semantic.text_primary else "transparent") sv) (
    Ui_components.with_props [Ui_components.Prop.hover_background Ui_components.control_hover]
      (Ui_components.button ~key:(match c with Some color -> "p-" ^ color | None -> "p-none")
         ~variant:`ghost ~style_class:"it" ~text:"" ~selected:(reactive selected sv)
         ~width:26 ~height:26 ~padding:0 ~corner_radius:13 ~main:`center ~cross:`center
         ~border_width:1
         ~label:(match c with
           | Some color -> I.tf "icon/color-value" [color]
           | None -> I.t "icon/reset-color")
         ~on_press:(fun _ -> set_preset c)
         [ row ~width:20 ~height:20 ~corner_radius:10 ~main:`center ~cross:`center
             ~background:(Option.value c ~default:Ui_theme.Semantic.surface_raised)
             (match c with
              | Some _ -> []
              | None -> [icon ~name:(`app "minus") ~point_size:14
                           ~foreground:Ui_theme.Semantic.text_primary []]) ]))
  in

  let content_view (s : pstate) count : t =
   Lui_elements.scoped (fun body ->
    let section label items = [label, chunks count items] in
    let used_section items =
      if items = [] then [] else section (I.t "ui/frequently-used") items
    in
    let rows =
      if String.trim s.q = "" then
        match s.tab with
        | Tab_all ->
          used_section (used_item_data ())
          @ section (I.tf "icon/emojis-count" [string_of_int (Emoji_mart.emoji_count ())])
              (emoji_items (take 32 (Lazy.force emoji_names)))
          @ section (I.tf "icon/icons-count" [string_of_int Icon_picker_names.inventory_count])
              (tabler_items (take 48 (icon_items ())))
        | Tab_emoji ->
          (if emoji_only then
             used_section (emoji_items (recent_emojis ()))
           else [])
          @ section (I.tf "icon/emojis-count" [string_of_int (Emoji_mart.emoji_count ())])
              (Lazy.force emoji_inventory)
        | Tab_icon ->
          section (I.tf "icon/icons-count" [string_of_int Icon_picker_names.inventory_count])
            (Lazy.force tabler_inventory)
      else
        let icons = if s.tab = Tab_emoji then [] else tabler_items (search_icons s.q) in
        let items = emoji_items s.emoji_results @ icons in
        if items = [] then []
        else section (I.tf "icon/matched-count" [string_of_int (List.length items)]) items
    in
    let grid = Array.of_list (List.concat_map snd rows) in
    let cursor = Signal.state sched (0, 0) in
    let render_row = render_row (Signal.value cursor) count in
    let _, rows = List.fold_left_map (fun start (label, lines) ->
      start + List.length lines, (label, List.mapi (fun i items -> start + i, items) lines))
      0 rows in
    let viewport_id = search_id ^ "-results" in
    let virtual_start = match List.rev rows with
      | (_, (index, _) :: _) :: _ -> index
      | _ -> 0 in
    (* A wheel scroll can unmount the keyboard cursor. Bring its row back
       into the virtual window before allowing Enter to commit it. *)
    let reveal ((row, _) as pos) =
      match Ui_services.dom_by_id (cell_id pos), Ui_services.dom_by_id viewport_id with
      | None, Some view ->
          view.set_scroll_top (float (max 0 (row - virtual_start) * row_extent));
          false
      | Some cell, Some view ->
          let _, y, _, h = cell.rect () and _, top, _, height = view.rect () in
          let visible = not (view.contains cell) || (y +. h > top && y < top +. height) in
          cell.scroll_into_view_nearest ();
          visible
      | _ -> false
    in
    let navigate key =
      let row, col = Signal.get_state cursor in
      let last r = List.length grid.(r) - 1 in
      let move r c =
        let pos = r, min c (last r) in
        Runtime.signal_set cursor pos;
        ignore (reveal pos);
        true
      in
      match key with
      | "ArrowRight" when col < last row -> move row (col + 1)
      | "ArrowRight" when row + 1 < Array.length grid -> move (row + 1) 0
      | "ArrowLeft" when col > 0 -> move row (col - 1)
      | "ArrowLeft" when row > 0 -> move (row - 1) (last (row - 1))
      | "ArrowDown" when row + 1 < Array.length grid -> move (row + 1) col
      | "ArrowUp" when row > 0 -> move (row - 1) col
      | "Enter" ->
          if reveal (row, col) then pick (List.nth grid.(row) col);
          true
      | _ -> false
    in
    Ui_services.dom_subscribe_field_key ~scope:body.ui_scope ~identifier:search_id
      ~unmodified:true (fun key ->
        s.q = !pending_query && Array.length grid > 0 && navigate key);
    let static_section ~first (label, rows) =
      let row_count = List.length rows in
      let body_height = 8 + (row_count * cell_size) + (Int.max 0 (row_count - 1) * cell_gap) in
      [render_row (`Heading (first, label));
       column ~gap:cell_gap ~padding_vertical:4 ~height:body_height ~min_height:body_height ~shrink:0.
         (List.map (fun items -> render_row (`Cells items)) rows)]
    in
    let content =
      if s.tab = Tab_all && String.trim s.q = "" then
        scroll ~accessibility_identifier:viewport_id ~grow:1. ~min_height:0 ~padding:0
          ~foreground_signal:(reactive (fun s ->
            Option.value s.preset ~default:"inherit") sv)
          [column ~gap:0 (List.concat (List.mapi (fun i sec -> static_section ~first:(i = 0) sec) rows))]
      else
        match List.rev rows with
        | [] -> column ~grow:1. []
        | (label, items) :: prefix ->
            let prefix = List.rev prefix in
            let sections =
              List.concat (List.mapi (fun i sec ->
                static_section ~first:(i = 0) sec @ [box ~height:4 ~min_height:4 ~shrink:0. []]) prefix)
              @ [render_row (`Heading (prefix = [], label))]
            in
            if Lui_ui.host context = Lui_protocol.GenericHost then
              let groups = Array.mapi (fun index rows -> index, rows) (Array.of_list (chunks 4 items)) in
              scroll ~accessibility_identifier:viewport_id ~grow:1. ~min_height:0 ~padding:0
                ~foreground_signal:(reactive (fun s ->
                  Option.value s.preset ~default:"inherit") sv)
                [ column ~gap:0
                    (sections
                     @ [ Virt_list.list ~key_of:(fun (index, _) -> string_of_int index)
                           ~estimate_size:(fun _ -> float (4 * row_extent)) ~initial_rows:2 ~overscan:2
                           ~render:(fun (_, rows) ->
                             column ~gap:0
                               (List.map
                                  (fun items ->
                                    box ~height:row_extent ~padding_vertical:cell_gap
                                      [render_row (`Cells items)])
                                  rows))
                           groups ]) ]
            else
              let source = Signal.constant sched (List.mapi (fun index row -> index, row) items) in
              column ~grow:1. ~min_height:0 ~gap:0
                ~foreground_signal:(reactive (fun s ->
                  Option.value s.preset ~default:"inherit") sv)
                (sections
                 @ [virtual_list ~accessibility_identifier:viewport_id ~key:("items-" ^ tab_name s.tab ^ "-" ^ s.q)
                      ~grow:1. ~min_height:0 ~padding:0 ~gap:0 ~item_extent:(float row_extent) ~overscan:2
                      [virtual_rows ~source ~key:fst ~cmp:Int.compare
                        ~mount:(fun row -> box ~height:row_extent ~padding_vertical:cell_gap
                          [reactive (fun (_, items) -> render_row (`Cells items)) row]) ()]])
    in
    (* Master parity: tab footer band (40px) on top, search band below
       it (~38px offset), body padded under both (96px). *)
    Ui_components.with_props
      [Ui_components.Prop.padding_top 96; Ui_components.Prop.padding_bottom 4;
       Ui_components.Prop.padding_horizontal 0]
      (column ~key:("bd-" ^ tab_name s.tab ^ "-" ^ s.q)
         ~style_class:("bd " ^ tab_name s.tab) ~grow:1. ~min_height:0
         ~background:"transparent"
         [content]))
  in

  (* cljs a.x: link-colored anchor filling the input height, 50% opacity *)
  let clear_search =
    if_ ~test:(reactive (fun s -> s.q <> "") sv)
      (Ui_components.with_props
         [ Ui_components.Prop.position `absolute
         ; Ui_components.Prop.inset_right 0.
         ; Ui_components.Prop.inset_top 0.
         ; Ui_components.Prop.opacity 0.5
         ; Ui_components.Prop.hover_opacity 0.8
         ; Ui_components.Prop.hover_foreground
             "var(--lx-accent-12, var(--ls-link-text-hover-color, hsl(var(--primary))))"
         ; Ui_components.Prop.cursor `pointer ]
         (button ~text:"" ~key:"clear" ~variant:`ghost ~height:32 ~min_width:0 ~min_height:0
            ~padding_horizontal:8 ~padding_vertical:0 ~cross:`center ~border_width:0
            ~background:"transparent"
            ~foreground:"var(--lx-accent-11, var(--ls-link-text-color))"
            ~label:(I.t "icon/clear-search")
            ~on_press:(fun _ ->
              on_input "";
              Option.iter (fun input -> input.Ui_services.focus ())
                (Ui_services.dom_query ".cp__emoji-icon-picker input"))
            [ Icons.icon ~size:14. "x" ]))
  in

  let tabs =
    if emoji_only then [ (Tab_emoji, I.t "icon/tab-emojis") ]
    else
      [ (Tab_all, I.t "icon/tab-all"); (Tab_emoji, I.t "icon/tab-emojis")
      ; (Tab_icon, I.t "icon/tab-icons") ]
  in

  (* Compact category affordance for one-column lanes: the text tab row
     cannot fit next to the color control in a ~43px side lane, so the
     tabs collapse into a small trigger showing the current category. The
     strip is a narrow vertical column that stays inside the picker's
     horizontal extent — a wide labeled menu would have to cover the
     parent menu (at 390px the lane's outer edge is only 8px from the
     viewport edge, so the width has nowhere else to go). It is rendered
     as ordinary in-surface content rather than a layered popover: a
     portaled nested popover is not owned by the parent picker layer, so
     its teardown cascades into dismissing the whole picker, while
     in-surface clicks are plain picker-internal clicks. *)
  let cat_icon_name = function
    | Tab_all -> "layout-grid"
    | Tab_emoji -> "mood-smile"
    | Tab_icon -> "icons"
  in
  let cat_option (t, label) =
    Ui_components.with_props
      [ Ui_components.Prop.hover_background "hsl(var(--secondary) / 0.7)"
      ; Ui_components.Prop.hover_foreground "hsl(var(--secondary-foreground))" ]
      (Ui_components.icon_button ~key:("cat-opt-" ^ tab_name t)
         ~variant:`ghost ~style_class:("category-option cat-opt-" ^ tab_name t)
         ~width:28 ~height:28 ~min_width:0 ~min_height:0 ~padding:0
         ~main:`center ~cross:`center ~corner_radius:6
         ~label ~tooltip:label
         ~icon:(Icons.name_ref (cat_icon_name t))
         ~selected:(reactive (fun s -> s.tab = t) sv)
         ~on_press:(fun _ ->
           update (fun s -> { s with cat_open = false });
           set_tab t)
         [])
  in
  let compact_cat_control =
    Ui_components.with_props
      [ Ui_components.Prop.position `relative ]
      (box ~key:"cat"
         [ Ui_components.icon_button ~variant:`outline
             ~style_class:(btn_outline_sm ^ " category-trigger")
             ~height:20 ~width:20 ~min_width:0 ~min_height:0
             ~padding:0 ~main:`center ~cross:`center ~corner_radius:6
             ~label:(I.t "icon/select-category")
             ~tooltip:(I.t "icon/select-category")
             ~icon:(reactive (fun s -> Icons.name_ref (cat_icon_name s.tab)) sv)
             ~on_press:(fun _ ->
               update (fun s -> { s with cat_open = not s.cat_open }))
             []
         ; if_ ~test:(reactive (fun s -> s.cat_open) sv)
             (Ui_components.with_props
                [ Ui_components.Prop.position `absolute
                ; Ui_components.Prop.z_index 2
                ; Ui_components.Prop.inset_top 24.
                ; Ui_components.Prop.inset_left 0. ]
                (column ~key:"cat-opts" ~gap:2 ~padding:4 ~corner_radius:8
                   ~border_width:1 ~shrink:0.
                   ~border_color:Ui_theme.Semantic.border_default
                   ~background:Ui_theme.Semantic.surface_elevated
                   ~style_class:"category-options"
                   (List.map cat_option tabs))) ])
  in

  let lane_padding compact element =
    Ui_parts.int_prop P.PaddingHorizontal
      ~value:(reactive (fun n -> if n <= 1 then compact else 12)
        (Signal.value columns))
      element
  in
  let compact_dim prop element =
    Ui_parts.int_prop prop
      ~value:(reactive (fun n -> if n <= 1 then 20 else 24)
        (Signal.value columns))
      element
  in
  let hd =
    lane_padding compact_row_padding @@ Ui_components.with_props
      [ Ui_components.Prop.position `absolute
      ; Ui_components.Prop.z_index 1
      ; Ui_components.Prop.inset_top 38.
      ; Ui_components.Prop.inset_left 0.
      ; Ui_components.Prop.inset_right 0.
      ; Ui_components.Prop.padding_top 10
      ; Ui_components.Prop.padding_bottom 4 ]
      (box ~key:"hd" ~background:"hsl(var(--popover))"
         ~padding_horizontal:12
         [ reactive
             ~equal:(fun (a, n) (b, m) ->
                n = m && (a : pstate).tab = b.tab && a.reset = b.reset)
             (fun (s, n) ->
                Ui_components.search_row
                  ~key:
                    ("sr-" ^ tab_name s.tab ^ "-" ^ string_of_int s.reset)
                  ~input_identifier:search_id ~input_data_attrs:["data-search-keys", "grid"]
                  ~height:32 ~font_size:"14px" ~line_height:"1"
                  ~pad_left:(if n <= 1 then 20 else 32)
                  ~pad_right:(if n <= 1 then 4 else 12)
                  ~borderless:true ~autofocus:true
                  ~on_appear:(fun _ ->
                    (* Popup activation can steal the initial autofocus;
                       retry briefly until this input owns it. *)
                    let rec focus_attempt attempt =
                      ignore (Ui_services.timers_timeout (fun () ->
                        if !alive && (get ()).reset = s.reset then
                          let focused =
                            match Ui_services.dom_query ".cp__emoji-icon-picker input",
                                  Ui_services.dom_active_element () with
                            | Some input, Some active ->
                                input.token = active.token || input.contains active
                            | _ -> false
                          in
                          if not focused then begin
                            Option.iter (fun input -> input.Ui_services.focus ())
                              (Ui_services.dom_query ".cp__emoji-icon-picker input");
                            if attempt < 20 then focus_attempt (attempt + 1)
                          end)
                        (if attempt = 0 then 0 else 32))
                    in
                    focus_attempt 0)
                  ~background:
                    "var(--lx-gray-03, var(--ls-tertiary-background-color, var(--rx-gray-03)))"
                  ~focus_background:
                    "var(--lx-gray-02, var(--ls-secondary-background-color, var(--rx-gray-02)))"
                  ~focus_shadow:"0 0 0 2px hsl(var(--background)), 0 0 0 4px hsl(var(--ring))"
                  ~placeholder:(placeholder_of s.tab)
                  ~text_signal:(reactive (fun s -> s.q) sv)
                  ~on_text:on_input
                  ~trailing:[ clear_search ]
                  ())
             search_layout ])
  in

  let tab_spacing prop compact normal element =
    Ui_parts.int_prop prop ~value:(reactive (fun n ->
      if not emoji_only && n < 6 then compact else normal) (Signal.value columns)) element
  in
  let ft =
    lane_padding 0 @@ Ui_components.with_props
      [ Ui_components.Prop.position `absolute
      (* Keep the tab band above the search band in the small overlap now
         that DOM order follows keyboard focus order. *)
      ; Ui_components.Prop.z_index 2
      ; Ui_components.Prop.inset_top 0.
      ; Ui_components.Prop.inset_left 0.
      ; Ui_components.Prop.inset_right 0. ]
      (row ~key:"ft" ~cross:`center ~padding_horizontal:12 ~padding_vertical:6 ~height:header_height ~on_frame:measure_header
         ~background:
           "var(--lx-gray-02, var(--ls-secondary-background-color, \
             var(--rx-gray-02)))"
         ~data_attrs:
           [ ( "style"
             , "box-sizing: border-box; border-top: 1px solid \
                var(--lx-gray-05, var(--ls-border-color, \
                hsl(var(--border))))" ) ]
         ([ tab_spacing P.Gap 0 8 @@
           row ~key:"tabs" ~grow:1. ~min_width:0 ~cross:`center
             ((if emoji_only then []
               else
                 [ if_ ~test:(reactive (fun n -> n <= 1) (Signal.value columns))
                     compact_cat_control ])
              @ List.map
                (fun (t, label) ->
                  if_ ~test:(reactive (fun n -> n > 1) (Signal.value columns))
                    (tab_spacing P.PaddingHorizontal 3 12 @@
                     Ui_parts.class_signal sv (fun s ->
                       if s.tab = t then "active tab-item" else "tab-item")
                       (Ui_components.with_props
                          [ Ui_components.Prop.opacity 1.
                          ; Ui_components.Prop.hover_background "hsl(var(--secondary) / 0.7)"
                          ; Ui_components.Prop.hover_foreground "hsl(var(--secondary-foreground))" ]
                          (Ui_components.button ~key:("tab-" ^ tab_name t)
                             ~variant:`ghost ~size:`sm ~corner_radius:4
                             ~text:label ~label ~on_press:(fun _ -> set_tab t) []))))
                tabs) ]
          (* cljs hides the color picker on the emoji tab; the tab band
             sits on top, so the palette menu opens downward *)
          @
          [ if_
              ~test:(reactive (fun s -> s.tab <> Tab_emoji) sv)
              (box ~key:"pal"
                 [ Ui_components.with_props
                     [ Ui_components.Prop.position `relative
                     ; Ui_components.Prop.overflow `hidden ]
                     (compact_dim P.WidthValue
                     @@ compact_dim P.HeightValue
                     @@ Ui_components.icon_button ~variant:`outline ~style_class:(btn_outline_sm ^ " color-picker")
                        ~height:24 ~width:24 ~min_width:0 ~min_height:0
                        ~padding:0 ~main:`center ~cross:`center ~corner_radius:6
                        ~label:(I.t "icon/select-color") ~icon:(`app "palette")
                     ~foreground:(reactive (fun s ->
                       Option.value s.preset ~default:"inherit") sv)
                        ~on_press:(fun _ ->
                          update (fun s -> { s with pal_open = not s.pal_open }))
                        [])
                 ; if_ ~test:(reactive (fun s -> s.pal_open) sv)
                     (Ui_components.menu_surface @@
                      popover ~transition:Ui_components.popover_transition ~key:"pal-pop"
                        ~padding:8 ~corner_radius:12 ~border_width:1
                        ~border_color:Ui_theme.Semantic.border_default
                        ~background:Ui_theme.Semantic.surface_elevated
                        ~target:(Anchor {side = `below; source = Parent;
                                         align = `end_; offset = 6.; align_offset = 0.})
                        ~on_dismiss:(fun _ ->
                          update (fun s -> { s with pal_open = false }))
                        [ row ~style_class:"color-picker-presets" ~gap:4
                            (List.map preset_btn preset_colors) ])
                 ]) ]
          @
          (if del then
             [ Ui_components.button ~text:"" ~variant:`outline ~key:"del" ~style_class:btn_outline_sm ~height:28
                 ~padding_vertical:4 ~padding_horizontal:12 ~corner_radius:4
                 ~data_attrs:[ ("data-action", "del") ]
                 ~tooltip:(I.t "ui/delete")
                 ~label:(I.t "ui/delete")
                 ~on_press:(fun _ -> choose Remove)
                 [ icon_el ~size:17. (Node_icon.tabler "trash") ] ]
           else [])))
  in

  (Ui_parts.int_prop Lui_protocol.HeightValue
     ~value:(reactive (fun s -> if s.tab = Tab_all || emoji_only then 408 else 400) sv)
   (Ui_components.with_props
     [ Ui_components.Prop.position `relative
     ; Ui_components.Prop.max_width_viewport 1.
     ; Ui_components.Prop.max_height_viewport 1.
     ; Ui_components.Prop.overflow `hidden ]
    (column ~style_class:"cp__emoji-icon-picker"
        ~width:picker_width ~min_width:0 ~shrink:1.
        ~data_attrs:[ ("data-keep-selection", "true") ]
        [ ft
        ; hd
        ; reactive
            ~equal:(fun (a, n) (b, m) ->
              n = m && a.q = b.q && a.tab = b.tab
              && a.emoji_results = b.emoji_results)
            content_view sv (Signal.value columns) ]))))
;;

(* `sub` positions the picker as a submenu (right edge of anchor);
   `emoji_only` restricts it to the Emojis tab (reaction picker) *)
type picker_opts = { emoji_only : bool; sub : bool }

let pop_cls =
  "ui__popover-content ls-icon-picker rounded-md border bg-popover \
   text-popover-foreground shadow-md outline-none animate-in \
   data-[side=bottom]:slide-in-from-top-2 \
   data-[side=left]:slide-in-from-right-2 \
   data-[side=right]:slide-in-from-left-2 \
   data-[side=top]:slide-in-from-bottom-2 focus:outline-none \
   focus-visible:outline-none z-50"

(* imperative entry: mount the picker view under the anchor through the
   shared popup layer; returns the view-overlay key the caller stores as
   its close handle *)
let open_picker_with_opts ~(anchor : Ui_services.el) ~(del : bool)
    ~(opts : picker_opts) ~(on_chosen : choice -> unit) : string =
  Emoji_mart.install ();
  let key_ref = ref "" in
  let content =
    picker_view ~del ~emoji_only:opts.emoji_only ~on_chosen
      ~close:(fun () -> S.remove_view_overlay !key_ref)
  in
  let key =
    if opts.sub then
      Properties_popup.open_anchored_right ~cls:pop_cls ~padding:0 anchor content
    else Properties_popup.open_anchored ~cls:pop_cls ~padding:0 anchor content
  in
  key_ref := key;
  key
;;

let open_picker ~(anchor : Ui_services.el) ~(del : bool)
    ~(on_chosen : choice -> unit) : unit =
  ignore
    (open_picker_with_opts ~anchor ~del
       ~opts:{ emoji_only = false; sub = false }
       ~on_chosen)
;;
