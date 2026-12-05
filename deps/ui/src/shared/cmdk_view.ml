(* Command palette overlay — mirrors components/cmdk/{core,list_item}.cljs.

   Portable owner for both runtimes: platform access goes through
   Cmdk_state's services record (installed per runtime by cmdk_host.ml)
   and Ui_services.

   DOM contract (e2e):
     .cp__cmdk__modal > .cp__cmdk >
       .cp__cmdk-input-row > input.cp__cmdk-search-input
       .cp__cmdk-scroller >
         per group: .cp__cmdk-group[data-cmdk-group-kind] >
           .cp__cmdk-group-header + .search-results >
             [data-item-index] > [data-cmdk-item][data-highlighted]
             [data-kb-highlighted]
       .hints *)

open Lui_elements

let if_ = Lui_elements.if_
let keyed = Lui_elements.keyed

module S = Cmdk_state

module Find_in_page = struct
  include Cmdk_state.Find_in_page

  let navigation_button ~key ~icon ~label ~state ~dispatch action =
    Ui_components.icon_button ~key ~variant:`ghost ~size:`icon ~width:28 ~height:28
      ~icon:(Icons.name_ref icon)
      ~label ~accessibility_identifier:("find-in-page-" ^ key)
      ~disabled:(reactive (fun s -> s.total = 0 || s.composing) state)
      ~on_press:(fun _ -> dispatch action)
      []

  (* The shell owns visibility, composition events and focus restoration;
     the page/ref/search owner supplies and reveals stable entity matches. *)
  let view ~i18n ~state ~dispatch () =
    row ~key:"find-in-page" ~gap:4 ~padding:4 ~cross:`center ~min_width:0
      ~accessibility_identifier:"find-in-page" ~style_class:"cp__find-in-page"
      ~background:"var(--lx-gray-02)" ~corner_radius:6
      [ Ui_components.text_field ~key:"query" ~grow:1. ~min_width:0
          ~accessibility_identifier:"find-in-page-query"
          ~label:(i18n "search.find-in-page/input-placeholder")
          ~placeholder:(i18n "search.find-in-page/input-placeholder")
          ~text:(reactive (fun s -> s.query) state)
          ~on_input:(function
            | "" -> dispatch Clear
            | query -> dispatch (Query query))
          ~on_submit:(fun _ -> dispatch Next) []
      ; text ~key:"count" ~accessibility_identifier:"find-in-page-count"
          ~value:(reactive (fun s -> Printf.sprintf "%d/%d" s.current s.total) state) []
      ; Ui_components.checkbox ~key:"case"
          ~accessibility_identifier:"find-in-page-match-case"
          ~label:(i18n "search.find-in-page/match-case")
          ~checked:(reactive (fun s -> s.match_case) state)
          ~on_toggle:(function
            | value -> dispatch (Match_case value)) []
      ; navigation_button ~key:"previous" ~icon:"chevron-up"
          ~label:(i18n "search.find-in-page/previous-result") ~state ~dispatch Previous
      ; navigation_button ~key:"next" ~icon:"chevron-down"
          ~label:(i18n "search.find-in-page/next-result") ~state ~dispatch Next
      ; Ui_components.icon_button ~key:"close" ~variant:`ghost ~size:`icon ~icon:(`app "x")
          ~label:(i18n "ui/close") ~width:28 ~height:28
          ~accessibility_identifier:"find-in-page-close"
          ~on_press:(fun _ -> dispatch Close) []
      ]
end
module Svs = Cmdk_services

let scroller_class = "cp__cmdk-scroller"

(* [data-cmdk-item] is the semantic hook; the visuals live in
   lui-overlay.css. cursor comes from data-hoverable, not a class *)

(* -- shui shortcut port (deps/shui/src/logseq/shui/shortcut.cljs) ---- *)

let g_cmd () = {js|⌘|js}
let g_win () = {js|⊞|js}
let g_ret () = {js|⏎|js}
let g_shift () = {js|⇧|js}
let g_opt () = {js|⌥|js}
let g_ctrl () = {js|⌃|js}
let g_up () = {js|↑|js}
let g_down () = {js|↓|js}
let g_left () = {js|←|js}
let g_right () = {js|→|js}
let g_bs () = {js|⌫|js}
let g_caps () = {js|⇪|js}

(* cljs print-shortcut-key — logical key -> display glyph/text *)
let print_shortcut_key (svs : Svs.t) key =
  let lower = String.lowercase_ascii key in
  let mac = svs.Svs.is_mac () in
  let result =
    if lower = "cmd" || lower = "command" || lower = "mod" || lower = g_cmd ()
    then (if mac then g_cmd () else "Ctrl")
    else if lower = "meta" then (if mac then g_cmd () else g_win ())
    else if lower = "return" || lower = "enter" || lower = g_ret () then g_ret ()
    else if lower = "shift" || lower = g_shift () then g_shift ()
    else if
      lower = "alt" || lower = "option" || lower = "opt" || lower = g_opt ()
    then (if mac then g_opt () else "Alt")
    else if lower = "ctrl" || lower = "control" || lower = g_ctrl ()
    then (if mac then g_ctrl () else "Ctrl")
    else if lower = "backspace" || lower = "delete" then g_bs ()
    else if lower = "up" then g_up ()
    else if lower = "down" then g_down ()
    else if lower = "left" then g_left ()
    else if lower = "right" then g_right ()
    else if lower = "capslock" then g_caps ()
    else if lower = "space" then "Space"
    else if lower = "tab" then "Tab"
    else if lower = "esc" || lower = "escape" then "Esc"
    else if String.length lower = 1 then String.uppercase_ascii lower
    else key
  in
  result

(* shortcut data: "mod shift+k" -> Sc_combo [mod;shift;k]; "g h" ->
   Sc_single g :: Sc_single h *)
type sc_group = Sc_combo of string list | Sc_single of string

let parse_binding b =
  String.split_on_char ' ' b
  |> List.filter (fun s -> s <> "")
  |> List.map (fun grp ->
         match String.split_on_char '+' grp with
         | [ k ] -> Sc_single k
         | ks -> Sc_combo ks)

(* shui-shortcut: bindings like ["mod+shift+k","g h"]; combos join keys
   with no separator, sequential keys sit apart *)
let is_combo = function Sc_combo _ -> true | Sc_single _ -> false

(* keycap: chrome on a wrapper row (Kbd admits typography only) —
   Ui_components owns the 20px slot / boxed / glow variants *)
let keycap svs key ~boxed ~glow k =
  Ui_components.keycap ~key ~boxed ~glow ~min_slot:20
    ~value:(print_shortcut_key svs k)

(* combo: one shared glowing container, separator strips between keys *)
let combo_el svs key keys =
  Ui_components.shortcut_combo ~key ~glow:true
    (List.concat
       (List.mapi
          (fun i k ->
            (if i > 0 then
               [ Ui_components.keycap_separator
                   ~key:(Printf.sprintf "sep%d" i) ]
             else [])
            @ [ keycap svs ~boxed:false ~glow:false (Printf.sprintf "k%d" i) k ])
          keys))

(* separate: sequential boxed glowing keycaps, 4px gap, no separators *)
let separate_el svs key keys =
  Ui_components.shortcut_separate ~key ~glow:false
    (List.mapi
       (fun i k ->
         keycap svs ~boxed:true ~glow:true (Printf.sprintf "k%d" i) k)
       keys)

(* chord: space-separated groups each rendered as a combo with a
   "then" separator *)
let chord_el svs key groups =
  let group_el gi grp =
    let keys =
      match grp with Sc_combo ks -> ks | Sc_single k -> [ k ]
    in
    Ui_components.shortcut_combo ~key:(Printf.sprintf "g%d" gi) ~glow:true
      (List.concat
         (List.mapi
            (fun ki k ->
              (if ki > 0 then
                 [ Ui_components.keycap_separator
                     ~key:(Printf.sprintf "gs%d" ki) ]
               else [])
              @ [ keycap svs ~boxed:false ~glow:false (Printf.sprintf "ck%d" ki) k ])
            keys))
  in
  Ui_components.shortcut_chord ~key
    (List.concat
       (List.mapi
          (fun gi grp ->
            (if gi > 0 then
               [ Ui_components.chord_separator
                   ~key:(Printf.sprintf "then%d" gi) () ]
             else [])
            @ [ group_el gi grp ])
          groups))

(* cljs compact: text-only spans for the show-more/less header link *)
let compact_el svs key keys =
  Ui_components.shortcut_compact ~key
    (List.mapi
       (fun i k ->
         Ui_components.compact_key ~key:(Printf.sprintf "c%d" i)
           ~value:(print_shortcut_key svs k))
       keys)

let shui_shortcut svs (binding : string) =
  let bindings =
    String.split_on_char ',' binding
    |> List.map String.trim
    |> List.filter (fun b -> b <> "")
  in
  column ~key:"sc"
    (List.concat
       (List.mapi
          (fun bi b ->
            let groups = parse_binding b in
            let body =
              if List.length groups > 1 && List.for_all is_combo groups then
                [ chord_el svs "chord" groups ]
              else
                let keys =
                  List.concat_map
                    (fun g ->
                      match g with Sc_combo ks -> ks | Sc_single k -> [ k ])
                    groups
                in
                (match groups with
                 | Sc_combo _ :: _ -> [ combo_el svs "combo" keys ]
                 | _ -> [ separate_el svs "sep" keys ])
            in
            [ row ~key:(Printf.sprintf "b%d" bi)
               
                body ])
          bindings))

(* cljs hints render each binding as one combo — a single boxed keycap
   group with separators between keys *)
let hint_shortcut svs keys = combo_el svs "hs" keys

(* cljs group-header link: (shui/shortcut "mod down" {:style :compact}) *)
let compact_shortcut svs s =
  let groups = parse_binding s in
  let keys =
    List.concat_map
      (fun g -> match g with Sc_combo ks -> ks | Sc_single k -> [ k ])
      groups
  in
  compact_el svs "cmp" keys

(* -- query highlight (list_item.cljs highlight-query) ----------------- *)

let str_normalize svs (s : string) = svs.Svs.normalize s

(* case-insensitive index of `sub` in `low` from `start`; -1 if none *)
let find_sub_ci sub low start =
  let m = String.length sub and n = String.length low in
  let rec go i =
    if i + m > n then -1
    else if String.sub low i m = sub then i
    else go (i + 1)
  in
  go start

(* cljs cmdk/highlight-content-query parses the worker's pfts markers
   into span/mark segments via text-util/cut-by *)
let pfts_segments text : (bool * string) list =
  let n = String.length text in
  let lo = String.length S.pfts_open and lc = String.length S.pfts_close in
  let rec go pos acc =
    let i = S.find_sub S.pfts_open text pos in
    if i < 0 then List.rev ((false, String.sub text pos (n - pos)) :: acc)
    else
      let j = S.find_sub S.pfts_close text (i + lo) in
      if j < 0 then List.rev ((false, String.sub text pos (n - pos)) :: acc)
      else
        go (j + lc)
          ((true, String.sub text (i + lo) (j - i - lo))
           :: (false, String.sub text pos (i - pos)) :: acc)
  in
  go 0 []

(* leftmost match across query terms (whitespace-split); ties keep the
   earliest term like a JS "a|b" alternation *)
let hl_segments ~query ~text : (bool * string) list =
  if S.find_sub S.pfts_open text 0 >= 0 then pfts_segments text
  else if String.trim query = "" || text = "" then [ (false, text) ]
  else
    (* indices must stay byte-aligned with [text]: cljs highlights via a
       case-insensitive regex on the raw title, so lowercase the original
       and compare normalized low with a normalized query *)
    let low = String.lowercase_ascii text in
    let terms =
      String.split_on_char ' ' (String.trim (String.lowercase_ascii query))
      |> List.filter (fun s -> s <> "")
    in
    let matches =
      List.filter_map
        (fun t ->
          let i = find_sub_ci t low 0 in
          if i < 0 then None else Some (i, i + String.length t))
        terms
    in
    if matches = [] then [ (false, text) ]
    else
      (* merge overlapping match ranges, keep leftmost-first *)
      let ranges =
        List.sort (fun (a, _) (b, _) -> compare a b) matches
        |> List.fold_left
             (fun acc (s, e) ->
               match acc with
               | (s', e') :: tl when s <= e' ->
                   (s', max e e') :: tl
               | _ -> (s, e) :: acc)
             []
        |> List.rev
      in
      let rec emit pos = function
        | [] ->
            if pos < String.length text then [ (false, String.sub text pos (String.length text - pos)) ]
            else []
        | (s, e) :: tl ->
            (if s > pos then [ (false, String.sub text pos (s - pos)) ] else [])
            @ (true, String.sub text s (e - s)) :: emit e tl
      in
      emit 0 ranges

(* Each hl segment is its own text element, and edge whitespace is
   trimmed by text shaping — mid-flow spaces must be nbsp to keep
   their advance like the inline cljs spans do. *)
let display_spaces s =
  if not (String.contains s ' ') then s
  else
    (* Insert one nonbreaking space without reinterpreting runtime text. *)
    let nbsp = {js| |js} in
    let b = Buffer.create (String.length s + 8) in
    String.iter
      (fun c ->
        if c = ' ' then Buffer.add_string b nbsp
        else Buffer.add_char b c)
      s;
    Buffer.contents b

(* Result content uses inline text; breadcrumb runs retain their single line. *)
let hl_span ?(single_line = false) key (item_sig : S.item Signal.signal)
    (title_of : S.item -> string) : t =
  let content =
    [ keyed
        ~source:
          (reactive
             (fun it ->
               hl_segments ~query:it.S.iq ~text:(title_of it)
               |> List.filter (fun (_, s) -> s <> "")
               |> List.mapi (fun i (hl, s) -> (i, hl, s)))
             item_sig)
        ~key:(fun (i, _, _) -> i)
        ~cmp:Stdlib.compare
        ~mount:(fun seg ->
          reactive
            (fun (index, hl, value) ->
              let value = if single_line then display_spaces value else value in
              text ~key:(string_of_int index) ~as_:(if hl then `Mark else `Span)
                ~padding:0 ~corner_radius:0
                ?background:(if hl then Some "var(--ls-page-mark-bg-color, #fef3ac)" else None)
                ?foreground:(if hl then Some "var(--ls-page-mark-color, #262626)" else None)
                ?white_space:(if single_line then Some `nowrap else None)
                ~value [])
            seg)
    ] in
  let attrs it =
    ["data-testid", String.concat "" (List.map snd
       (hl_segments ~query:it.S.iq ~text:(title_of it)))] in
  if single_line then
    Ui_components.with_props [Ui_components.Prop.overflow `hidden]
      (row ~key ~gap:0 ~cross:`center ~min_width:0
         ~data_attrs:(reactive attrs item_sig) content)
  else text ~key ~as_:`Span ~data_attrs:(reactive attrs item_sig) content

let badge_el ?(compact=false) svs key =
  Ui_components.cmdk_badge ~key ~compact
    ~value:(svs.Svs.i18n "cmdk/current-page-badge") ()

(* -- item row -------------------------------------------------------- *)

let wrapper_attrs (it : S.item) =
  [ ("data-item-index", string_of_int it.S.idx)
  ; ("data-item-key", it.S.ikey) ]

let row_data_attrs (it : S.item) =
  [ ("data-cmdk-item", "true")
  ; ("data-item-index", string_of_int it.S.idx)
  ; ("data-item-key", it.S.ikey)
  ; ( "data-highlighted"
    , (if it.S.ihl && not it.S.imouse then "true" else "false") ) ]
  @ (if it.S.imouse then [ ("data-hoverable", "true") ] else [])
  @ (if it.S.ihl && not it.S.imouse then [ ("data-kb-highlighted", "true") ]
     else [])

(* isc parses to kbd cells inside a reactive slot remounting only on
   isc change *)
let shortcut_slot svs (item_sig : S.item Signal.signal) : t =
  if_
    ~test:(reactive (fun (it : S.item) -> it.S.isc <> "") item_sig)
    (Ui_components.shortcut_slot ~key:"sc-row"
       ~opacity:
         (reactive
            (fun (it : S.item) -> if it.S.ihl then 1. else 0.9)
            item_sig)
       [ reactive
           ~equal:(fun (a : S.item) b -> a.S.isc = b.S.isc)
           (fun it -> shui_shortcut svs it.S.isc)
           item_sig
       ])

(* data-item-index / data-item-key drive the delegated click +
   mousemove dispatch; [data-cmdk-item][data-hoverable][data-highlighted]
   [data-kb-highlighted] is the lui-overlay.css row contract (and the
   e2e locator) *)
let item_row svs (st : S.t) (item_sig : S.item Signal.signal) : t =
  (* header presence is fixed per item (baked at item build); the
     one-time read picks the 2px top spacer vs the 6px pad *)
  let header =
    match (Signal.get item_sig).S.header with
    | Some _ ->
        Some
          (Ui_components.cmdk_item_header ~key:"hdr"
             [ text ~key:"hdr-text" ~font_weight:300 ~font_size:"12px" ~line_height:"16px"
                 ~grow:1. ~min_width:0 ~white_space:`nowrap ~text_overflow:`ellipsis
                 ~overflow:`hidden
                 ~value:(reactive (fun it -> Option.value ~default:"" it.S.header) item_sig) []
             ; if_
                 ~test:
                   (reactive
                      (fun (it : S.item) -> it.S.ibadge = S.Header_badge)
                      item_sig)
                 (* compact matches crumb line-height (cljs single-line badge) *)
                 (badge_el ~compact:true svs "hb")
             ])
    | None -> None
  in
  box ~key:(S.item_dom_key (Signal.get item_sig))
    ~data_attrs:(reactive (fun it -> wrapper_attrs it) item_sig)
    [ (* pressable: the delegated document click can't see inside the
         native tree — on_press routes row clicks to the item directly *)
      Ui_parts.pressable
        ~on_press:(fun _ ->
          if (S.get st).open_ then S.run_item st (Signal.get item_sig))
        ((* state-channel signals bound on the item column: kb highlight
            paints the chosen-row tokens; a mouse hover paints the same
            bg plus the light ring (cleared in dark via the --lx-cmdk-*
            tokens) *)
         Ui_components.cmdk_item_row ~key:"item"
           ~on_press_detail:(function
             | detail when (S.get st).open_ ->
                 let item = Signal.get item_sig in
                 if detail.modifiers land 2 <> 0 then begin
                   S.set_hl st item.S.idx true;
                   S.run_highlighted_sidebar st
                 end else S.run_item st item
             | _ -> ())
           ~data_attrs:(reactive row_data_attrs item_sig)
           ~background:
             (reactive
                (fun (it : S.item) ->
                  if it.S.ihl && not it.S.imouse then
                    "var(--lx-gray-03, var(--lx-cmdk-chosen-bg))"
                  else "transparent")
                item_sig)
           ~shadow:
             (reactive
                (fun (it : S.item) ->
                  if it.S.ihl && not it.S.imouse then
                    "var(--lx-cmdk-kb-shadow)"
                  else "none")
                item_sig)
           ~hover_background:
             (reactive
                (fun (it : S.item) ->
                  if it.S.imouse then
                    "var(--lx-gray-03, var(--lx-cmdk-chosen-bg))"
                  else "transparent")
                item_sig)
           ~hover_ring:
             (reactive
                (fun (it : S.item) ->
                  if it.S.imouse then
                    if it.S.ihl then "var(--lx-cmdk-hover-ring-hl)"
                    else "var(--lx-cmdk-hover-ring)"
                  else "none")
                item_sig)
           ~cursor:
             (reactive
                (fun (it : S.item) ->
                  if it.S.imouse then `pointer else `default)
                item_sig)
           ~header
           ~main:
             (Ui_components.cmdk_item_main ~key:"main"
                [ Ui_components.cmdk_icon_chip ~key:"icon"
                    [ reactive
                        ~equal:(fun (a : S.item) b -> a.iicon = b.iicon)
                        (fun it -> match it.S.iicon with
                         | None -> box []
                         | Some value -> row ~key:"iccp" ~style_class:"icon-cp-container"
                             ~cross:`center [svs.Cmdk_services.render_icon ~size:14 value])
                        item_sig
                    ]
                ; Ui_components.cmdk_item_body ~key:"txt"
                    [ row ~key:"title" ~gap:0 ~cross:`start ~min_width:0
                        [ if_
                            ~test:(reactive (fun (it : S.item) -> it.inline_icon <> None) item_sig)
                            (reactive
                               ~equal:(fun (a : S.item) b -> a.inline_icon = b.inline_icon)
                               (fun it -> match it.S.inline_icon with
                                | None -> box []
                                | Some value -> Ui_components.with_props [Ui_components.Prop.margin_right 4]
                                    (svs.Cmdk_services.render_icon ~size:14 value))
                               item_sig)
                        ; Ui_components.with_props [Ui_components.Prop.grow 1.]
                            (Ui_components.cmdk_main_text ~key:"main-text"
                               [ hl_span "label" item_sig (fun it -> it.S.ititle)
                               ; if_
                                   ~test:
                                     (reactive
                                        (fun (it : S.item) ->
                                          it.S.ibadge = S.Text_badge)
                                        item_sig)
                                   (Ui_components.with_props [Ui_components.Prop.margin_left 4]
                                      (badge_el ~compact:true svs "tb"))
                               ; if_
                                   ~test:
                                     (reactive
                                        (fun (it : S.item) -> it.S.info <> None)
                                        item_sig)
                                   (Ui_components.cmdk_info_text ~key:"info"
                                      [ text ~key:"dash" ~as_:`Span
                                          ~value:{js| — |js} []
                                      ; hl_span "info-hl" item_sig
                                          (fun it ->
                                            Option.value ~default:"" it.S.info)
                                      ])
                               ])
                        ]
                    ]
                ; shortcut_slot svs item_sig
                ]))
    ]

(* -- group ----------------------------------------------------------- *)

let gid_name = function
  | S.G_create -> "create"
  | S.G_current_page -> "current-page"
  | S.G_nodes -> "nodes"
  | S.G_recently_updated -> "recently-updated"
  | S.G_commands -> "commands"
  | S.G_files -> "files"
  | S.G_filters -> "filters"
  | S.G_codes -> "codes"
  | S.G_themes -> "themes"

let gid_label svs = function
  | S.G_create -> svs.Svs.i18n "cmdk.group/create"
  | S.G_current_page -> svs.Svs.i18n "cmdk.group/current-page"
  | S.G_nodes -> svs.Svs.i18n "cmdk.group/nodes"
  | S.G_recently_updated -> svs.Svs.i18n "cmdk.group/recently-updated"
  | S.G_commands -> svs.Svs.i18n "cmdk.group/commands"
  | S.G_files -> svs.Svs.i18n "cmdk.group/files"
  | S.G_filters -> svs.Svs.i18n "cmdk.group/filters"
  | S.G_codes -> svs.Svs.i18n "cmdk.group/codes"
  | S.G_themes -> svs.Svs.i18n "cmdk.group/themes"

(* cljs group header: title click toggles more/less; the trailing link
   (hidden while a filter is active) shows a compact mod+down/up hint *)
let group_header svs (st : S.t) (g : S.group) : t =
  let toggle _ =
    S.toggle_expand st g.S.gid (not g.S.gexpanded)
  in
  Ui_components.cmdk_group_header ~key:"gheader"
    [ Ui_components.cmdk_group_title ~key:"gtitle" ~value:g.S.gtitle
        ~on_press:toggle
    ; Ui_components.cmdk_group_count ~key:"gcount"
        ~value:
          (if g.S.gtotal >= 99 then "99+"
           else string_of_int g.S.gtotal)
    ; spacer ~key:"gsp" ~grow:1. []
    ; (if (g.S.gtotal > g.S.glimit || g.S.gexpanded)
          && not g.S.gfilter_active
          && not (S.get st).S.sidebar
       then
         Ui_components.cmdk_group_more ~key:"gmore" ~on_press:toggle
           [ text ~key:"lbl" ~white_space:`nowrap
               ~value:
                 (if g.S.gexpanded then svs.Svs.i18n "ui/show-less"
                  else svs.Svs.i18n "ui/show-more")
               []
           ; compact_shortcut svs
               (if g.S.gexpanded then "mod up" else "mod down")
           ]
       else spacer ~key:"gmore" [])
    ]

(* Master keeps the standalone Create group in its action cache while
   filtered rendering admits only the selected group (and current page
   alongside Nodes). Keep that cache/renderer boundary explicit. *)
let rendered_groups (v : S.view) =
  List.filter (fun (g : S.group) -> match v.S.filter with
    | None -> true
    | Some S.G_nodes -> g.S.gid = S.G_nodes || g.S.gid = S.G_current_page
    | Some gid -> g.S.gid = gid) v.S.groups

let group_el svs (st : S.t) (group_sig : S.group Signal.signal) : t =
  Ui_components.cmdk_group ~key:(gid_name (Signal.get group_sig).S.gid)
    ~kind:(gid_name (Signal.get group_sig).S.gid)
    (* the bottom hairline mirrors :last-child's missing border — a group
       is last when its gid closes the view's group list *)
    ~last:
      (reactive
         (fun (v : S.view) (g : S.group) ->
           match List.rev (rendered_groups v) with
           | last :: _ -> last.S.gid = g.S.gid
           | [] -> true)
         (Signal.value st.S.vs) group_sig)
    ~pad:(if (Signal.get group_sig).S.gid = S.G_create then 0 else 4)
    [ reactive
        ~equal:(fun (a : S.group) b ->
          (a.S.gid = S.G_create) = (b.S.gid = S.G_create)
          && a.S.gtitle = b.S.gtitle
          && a.S.gtotal = b.S.gtotal
          && a.S.glimit = b.S.glimit
          && a.S.gexpanded = b.S.gexpanded
          && a.S.gfilter_active = b.S.gfilter_active)
        (fun g ->
          if g.S.gid = S.G_create then spacer ~key:"gheader" ~grow:0. ~height:0 []
          else group_header svs st g)
        group_sig
    ; column ~key:"results" ~style_class:"search-results"
        [ keyed
            ~source:(reactive (fun (g : S.group) -> g.S.gitems) group_sig)
            ~key:S.item_dom_key
            ~cmp:Stdlib.compare
            ~mount:(fun item_sig -> item_row svs st item_sig)
        ]
    ]

(* -- palette body ---------------------------------------------------- *)

let groups_body svs st : t =
 Lui_elements.scoped (fun _ ->
  (keyed
     ~source:
       (reactive rendered_groups
          (Signal.value (st.S.vs)))
     ~key:(fun (g : S.group) -> gid_name g.S.gid)
     ~cmp:Stdlib.compare
     ~mount:(fun g -> group_el svs st g)))

let search_only_chip svs st (gid : S.group_id) =
  Ui_components.cmdk_search_only ~key:"search-only"
    [ Ui_components.cmdk_search_only_row ~key:"row"
        [ text ~key:"lbl"
            ~value:(svs.Svs.i18n "cmdk.filter/only-label") []
        ; Ui_components.cmdk_search_only_name ~key:"grp"
            ~value:(gid_label svs gid)
        ; Ui_components.cmdk_search_only_clear ~key:"clr"
            ~label:(svs.Svs.i18n "ui/close")
            ~on_press:(fun _ -> S.clear_filter st)
        ]
    ]

let scroller svs st : t =
  let view_sig = Signal.value (st.S.vs) in
  (* cmdk_scroller owns the single column scroll children stack into
     (scroll children share a grid cell); bottom pad scrolls the last
     row clear of the hints bar — the sidebar has none *)
  Ui_components.cmdk_scroller ~key:"scroller"
    ~bottom_pad:(if (S.get st).S.sidebar then 0 else 56)
    [ reactive
        (fun (v : S.view) ->
          match v.S.filter with
          | Some gid -> search_only_chip svs st gid
          | None -> spacer ~key:"chip" ~grow:0. ~height:0 [])
        view_sig
    ; groups_body svs st
    ; if_
        ~test:
          (reactive
             (fun (v : S.view) ->
               v.S.input <> ""
               && not
                    (List.exists
                         (fun (g : S.group) -> g.S.gitems <> [])
                         (rendered_groups v)))
             view_sig)
        (Ui_components.cmdk_empty ~key:"empty"
           [ text ~key:"empty-t"
               ~value:(svs.Svs.i18n "search/no-result") [] ])
    ]

(* -- input row -------------------------------------------------------- *)

let input_row ?(on_input_change = fun _ -> ()) ?on_blur svs st : t =
  let view_sig = Signal.value (st.S.vs) in
  Ui_components.cmdk_input_row ~key:"input-row"
    [ (* prod's .cp__cmdk-input-row has no leading glyph — the input is
         flush-left; older cljs baselines that showed a dimmed magnifier
         are stale *)
      (* move_mode can flip while the palette stays open (move-blocks
         command); the placeholder updates in place via the signal *)
      Ui_components.cmdk_search_input ~key:"input"
        ~text_signal:(reactive (fun (v : S.view) -> v.S.input) view_sig)
        ~placeholder:
          (reactive
             (fun (v : S.view) ->
               if v.S.move_mode then
                 svs.Svs.i18n "cmdk.input/move-blocks-placeholder"
               else svs.Svs.i18n "cmdk.input/default-placeholder")
             view_sig)
        ~on_text:(fun q ->
          on_input_change q;
          S.on_input st q)
        ?on_blur
        ()
    ]

(* -- hints ------------------------------------------------------------- *)

let hint_button svs label keys on_press =
  Ui_components.cmdk_hint_button ~key:("hb-" ^ label) ~label
    ~on_press:(fun _ -> on_press ())
    [ Ui_components.with_props
        [ Ui_components.Prop.opacity 0.6 ]
        (text ~key:"t" ~style_class:"cp__cmdk-hint-label" ~value:label [])
    ; hint_shortcut svs keys ]

(* cljs tip: random per mount between "Press / to filter search
   results" and "Press ⌘⏎ to open search in the sidebar"; clear-filter
   tip while a filter is active. The {1} slot renders as a kbd
   shortcut. *)
let tip_el svs (filtered, tip) =
  let key, keys, combo =
    if filtered then ("cmdk.tip/clear-filter", [ "esc" ], false)
    else if tip = 0 then ("cmdk.tip/filter-results", [ "/" ], false)
    else ("cmdk.tip/open-sidebar", [ "mod"; "return" ], true)
  in
  let text_ = svs.Svs.i18n key in
  let parts = String.split_on_char '{' text_ in
  let pre, post =
    match parts with
    | [ a; b ] ->
        ( a
        , (match String.split_on_char '}' b with
           | [ _; c ] -> c
           | _ -> "") )
    | _ -> (parts |> String.concat "{", "")
  in
  (* The row gap supplies the spacing around the shortcut. Native text
     measures edge whitespace that the browser collapses at each flex item. *)
  Ui_components.cmdk_tip ~key:"tip"
    [ text ~key:"pre" ~value:(String.trim pre) []
    ; (if combo then combo_el svs "tipsc" keys
       else separate_el svs "tipsc" keys)
    ; text ~key:"post" ~value:(String.trim post) [] ]

let hint_action_of ~move_mode (it : S.item) =
  match it.S.act with
  | S.Create_page _ | S.Create_tag _ -> (`create, false)
  | S.Set_filter _ -> (`filter, false)
  | S.Run _ -> (`trigger, false)
  | S.Open_page _ | S.Open_block _ ->
      if move_mode then (`trigger, false) else (`open_, true)
  | S.Open_file _ -> (`open_, false)
  | S.Select_theme _ -> (`theme, false)

let action_hints svs st action =
  let primary label =
    hint_button svs (svs.Svs.i18n label) [ "return" ]
      (fun () -> S.run_highlighted st)
  in
  let btns =
    match action with
    | None -> []
    | Some action -> (
        match action with
        | `open_, has_ref ->
            [ primary "cmdk.action/open"
            ; hint_button svs
                (svs.Svs.i18n "cmdk.action/open-in-sidebar")
                [ "shift"; "return" ]
                (fun () -> S.run_highlighted_sidebar st)
            ]
            @ (if has_ref then
                 [ hint_button svs (svs.Svs.i18n "cmdk.action/copy-ref")
                     [ "mod"; "c" ]
                     (fun () -> ignore (S.copy_highlighted_ref st)) ]
               else [])
        | `create, _ ->
            [ primary "cmdk.action/create" ]
        | `filter, _ ->
            [ primary "cmdk.action/filter" ]
        | `trigger, _ ->
            [ primary "cmdk.action/trigger" ]
        | `theme, _ ->
            [ primary "cmdk.action/apply-theme" ]
        )
  in
  Ui_components.cmdk_hints_group ~key:"actions" btns

let hints svs st : t =
 Lui_elements.scoped (fun _ ->
  (Ui_components.cmdk_hints_bar ~key:"hints"
    [ Ui_components.cmdk_hints_inner ~key:"hints-inner"
        [ Ui_components.cmdk_hints_row ~key:"hints-row"
            [ Ui_components.cmdk_hints_label ~key:"hint-label"
                ~value:(svs.Svs.i18n "cmdk.tip/label")
            ; reactive
                (fun (v : S.view) ->
                  tip_el svs (v.S.filter <> None, v.S.tip))
                (Signal.value (st.S.vs))
            ]
        ]
    ; (* The hint bar only changes when the highlighted action changes. *)
      reactive
        (action_hints svs st)
        (Signal.map
           (fun v ->
             let selected = S.highlighted_item v in
             let item =
               match selected, S.flat_items v with
               | Some { S.act = (S.Create_page _ | S.Create_tag _); _ }, items
                 when Array.length items > 0 ->
                   (match items.(0).S.act with
                    | S.Open_page _ | S.Open_block _ -> Some items.(0)
                    | _ -> selected)
               | _ -> selected in
             Option.map (hint_action_of ~move_mode:v.S.move_mode) item)
           (Signal.value (st.S.vs)))
    ]))

let palette svs st : t =
  Ui_components.cmdk_palette ~key:"cmdk" ~owner:"modal" ~sidebar:false
    [ input_row svs st; scroller svs st; hints svs st ]

(* cljs cmdk-block: the :sidebar? variant renders the same cp__cmdk body
   inside .cp__cmdk__block, without the modal shell and without the hints
   row ((when-not sidebar? (hints))) *)
type sidebar_instance =
  { owner : string
  ; state : S.t
  ; title_query : string Signal.state
  ; mutable committed_query : string
  }

let sidebar_title_query instance = Signal.value instance.title_query

let sidebar ~commit_query instance : t =
  let st = instance.state in
  let on_input_change = Signal.set instance.title_query in
  let on_blur () =
    let query = (S.get st).S.input in
    on_input_change query;
    instance.committed_query <- query;
    commit_query query;
    Ui_services.request_flush ()
  in
  Ui_components.cmdk_palette ~key:instance.owner ~owner:instance.owner ~sidebar:true
    [ input_row ~on_input_change ~on_blur st.S.svs st; scroller st.S.svs st ]

(* -- delegated event handlers -------------------------------------------- *)

let focus_body_after_close st =
  ignore (Ui_services.timers_timeout (fun () ->
    ignore (Ui_services.timers_timeout (fun () ->
      if not (S.get st).S.open_ then Ui_services.dom_focus_body ()) 0)) 0)

let handle_keydown st (ev : Svs.key_ev) : Svs.key_answer =
  let v = S.get st in
  let no = { Svs.prevent = false; stop = false } in
  let matches = st.S.svs.Svs.matches_shortcut in
  let mod_key = if st.S.svs.Svs.is_mac () then ev.Svs.meta else ev.Svs.ctrl in
  if ev.Svs.composing && ev.Svs.key = "Enter" then no
  else if not v.S.sidebar
          && (matches "go/search" ev || matches "command-palette/toggle" ev) then begin
    if v.S.open_ then (if matches "command-palette/toggle" ev then S.close st)
    else if matches "command-palette/toggle" ev then S.open_commands st
    else S.open_palette st;
    { Svs.prevent = true; stop = true }
  end else if not v.S.sidebar && not v.S.open_ && matches "editor/move-blocks" ev then begin
    S.open_palette ~move:true st;
    { Svs.prevent = true; stop = true }
  end else if v.S.open_ then
    let key =
      match ev.Svs.key with
      | "n" when ev.Svs.ctrl -> "ArrowDown"
      | "p" when ev.Svs.ctrl -> "ArrowUp"
      | key -> key
    in
    match key with
    | "Escape" ->
        if S.clear_or_close st then (
          if not (S.get st).S.open_ then focus_body_after_close st;
          { Svs.prevent = true; stop = true })
        else no
    | "Tab" when not v.S.sidebar
        && not (ev.Svs.shift || ev.Svs.meta || ev.Svs.ctrl || ev.Svs.alt)
        && Option.fold ~none:false
             ~some:(fun el -> el.Ui_services.closest ".cp__cmdk-search-input" <> None)
             (Ui_services.dom_active_element ()) ->
        (match Ui_services.dom_query ".cp__cmdk__modal .cp__cmdk-hint" with
         | Some action ->
             action.Ui_services.focus ();
             { Svs.prevent = true; stop = true }
         | None -> no)
    | "ArrowDown" ->
        if mod_key then
          Option.iter (fun gid -> S.toggle_expand st gid true) (S.hl_group st)
        else S.move_hl st 1;
        { Svs.prevent = true; stop = true }
    | "ArrowUp" ->
        if mod_key then
          Option.iter (fun gid -> S.toggle_expand st gid false) (S.hl_group st)
        else S.move_hl st (-1);
        { Svs.prevent = true; stop = true }
    | "Enter" ->
        (* cljs consume-open-search-sidebar-keydown! binds mod+enter
           before the highlighted-item action *)
        let press_filter_close =
          v.S.sidebar && not mod_key
          && Option.exists (fun el ->
            el.Ui_services.closest ".cp__cmdk-search-only-clear" <> None)
            (Ui_services.dom_active_element ()) in
        if mod_key then
          S.open_search_sidebar st
        else if ev.Svs.ctrl && ev.Svs.alt then S.run_highlighted_floating st
        else if ev.Svs.alt && ev.Svs.shift then S.run_highlighted_layout st ~split:true
        else if ev.Svs.alt then S.run_highlighted_layout st ~split:false
        else if ev.Svs.shift then S.run_highlighted_sidebar st
        else S.run_highlighted st;
        (* Master runs the result action and allows the focused button's
           default press to clear the filter. *)
        { Svs.prevent = not press_filter_close; stop = true }
    | "c" when mod_key && v.S.sidebar && ev.Svs.query_text_selected ->
        { Svs.prevent = false; stop = true }
    | "c" when mod_key ->
        if S.copy_highlighted_ref st then { Svs.prevent = true; stop = true }
        else no
    | "o" when mod_key ->
        S.open_current_item_link st;
        no
    | _ -> no
  else no

let sidebar_counter = ref 0

(* Allocate in the keyed pane's scope, outside its index/item rendering.
   The opaque root also keeps arbitrary query text out of selectors. *)
let make_sidebar ~services ~query ~is_collapsed ctx =
  incr sidebar_counter;
  let owner = "cmdk-sidebar-" ^ string_of_int !sidebar_counter in
  let root = "[data-cmdk-owner=\"" ^ owner ^ "\"]" in
  let services = services root in
  let initial_query = Signal.get query in
  let state = S.make_sidebar ctx.Lui_ui.ui_scheduler services initial_query in
  let instance =
    { owner; state; title_query = Signal.state ctx.Lui_ui.ui_scheduler initial_query
    ; committed_query = initial_query }
  in
  let subscription = Signal.subscribe ~emit_initial:false query (fun restored_query ->
    (* Blur publishes its own commit without interrupting a result click.
       A different saved query comes from sidebar history. *)
    if restored_query <> instance.committed_query then begin
      instance.committed_query <- restored_query;
      Signal.set instance.title_query restored_query;
      ignore (Ui_effect.issue state.S.reveal_req);
      S.set_in state (fun v -> { v with input = restored_query });
      services.Svs.reset_search_scroll ();
      S.refresh state
    end)
  in
  Signal.on_dispose ctx.Lui_ui.ui_scope (fun () ->
    Signal.dispose_subscription subscription);
  Signal.on_dispose ctx.Lui_ui.ui_scope (fun () -> S.cancel_requests state);
  services.Svs.install_listeners ctx.Lui_ui.ui_scope
    { Svs.key =
        (fun ev ->
          if not (S.is_open ())
             && Option.exists (fun el -> el.Ui_services.closest root <> None)
                  (Ui_services.dom_active_element ())
          then handle_keydown state ev
          else { Svs.prevent = false; stop = false })
    ; click = (fun _ -> ())
    ; mousemove = (fun _ -> ())
    ; composition = S.on_composition state };
  (* Focus after the keyed pane mounts. Reordering or expanding a
     retained pane does not mount a new search. *)
  if not (is_collapsed ()) then
    ignore (Ui_effect.timeout ~scope:ctx.Lui_ui.ui_scope 0 (fun () ->
      if not (is_collapsed () || S.is_open ()) then services.Svs.focus_search_input ()));
  instance

let handle_click st (ev : Svs.click_ev) =
  (* The retained search button owns its press. Opening here as well
     would make the button's toggle close the same click again. *)
  if ev.Svs.search_button then ()
  else (
    (* outside click closes: the (unstyled) LUI backdrop does not
       cover the page, so dismiss here too *)
    if (S.get st).S.open_ && not ev.Svs.inside_modal then S.close st;
    match ev.Svs.item_key with
    | Some key ->
        let v = S.get st in
        (match
           List.find_opt
             (fun (it : S.item) -> it.S.ikey = key)
             (Array.to_list (S.flat_items v))
         with
         | Some it ->
             if ev.Svs.shift then begin
               S.set_hl st it.S.idx true;
               S.run_highlighted_sidebar st
             end else S.run_item st it
         | None -> ())
    | None -> ())

let handle_mousemove st (ev : Svs.move_ev) =
  let v = S.get st in
  if v.S.open_ && ev.Svs.moved && ev.Svs.inside_cmdk then
    match ev.Svs.item_index with
    | Some i when i <> v.S.hl -> S.set_hl st i true
    | Some _ -> S.set_hl st v.S.hl true
    | None -> ()

(* The host owns modal placement, focus trapping, and dismissal. *)
let modal_shell svs st =
  (* prod .ui__dialog-content measures 898 border-box at 1280 *)
  let width viewport = Float.min 898. ((viewport *. 0.9) +. 2.) in
  Ui_components.dialog ~key:"cmdk-shell" ~width ~padding:0 ~style_class:"ls-dialog-cmdk"
    ~on_dismiss:(fun _ ->
      S.close st;
      focus_body_after_close st)
    [ Ui_components.cmdk_modal ~key:"modal" [ palette svs st ] ]

let render ~(services : Svs.t) (_ms : 'a Signal.signal) : t =
 Lui_elements.scoped (fun context ->
  let st = S.make context.Lui_ui.ui_scheduler services in
  services.Svs.install_listeners context.Lui_ui.ui_scope
    { Svs.key = handle_keydown st
    ; click = handle_click st
    ; mousemove = handle_mousemove st
    ; composition = S.on_composition st };
  (* The keyed box gives the conditional its own reconcile-stable parent:
     spliced directly under #app-container its dynamic segment goes stale
     after navigation and later mounts emit an inconsistent op batch *)
  (box ~key:"cmdk_view"
    [ if_
        ~test:
          (reactive (fun (v : S.view) -> v.S.open_)
             (Signal.value (st.S.vs)))
        (modal_shell services st) ]))
