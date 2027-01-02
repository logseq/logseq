(* Autocomplete + context-menu overlays — mirrors editor.cljs
   auto-complete (.ui__popover-content > #ui__ac > #ui__ac-inner >
   [.ui__ac-group-name] .menu-link-wrap > a#ac-<i>.menu-link[.chosen])
   and content.cljs custom context menus (.ls-context-menu-content).

   The shells are popover nodes: ~at:(x,y) positions the positioner in
   viewport coords and the node mounts under the renderer's body-level
   .lui-popup-portal (hit-tested by Popups_state.inside); they are
   dismissed on outside click / Escape. *)

open Promise_ext
open Lui_elements

module S = Popups_state
module U = I18n
module P = Lui_protocol
module Preview_rows = Map.Make (String)

(* -- autocomplete item ----------------------------------------------- *)

(* The Query item's help glyph uses the menu foreground at 30% opacity. *)
let ac_help_el : t =
  box ~key:"help" ~style_class:"ls-ac-help" ~shrink:0. ~opacity:0.3
    [ icon ~key:"hc" ~name:(Icons.name_ref "query-help") ~point_size:16
        ~style_class:"icon" [] ]
;;

(* cljs search-handler/highlight-exact-query: a whole-word hit renders
   as <mark> — a text kind carrying the same --ls-page-mark colors *)
let mark_el ~key s =
  text ~key ~value:s
    ~background:"var(--ls-page-mark-bg-color, #fef3ac)"
    ~foreground:"var(--ls-page-mark-color, #262626)" []
;;

let text_span ~key s = text ~key ~value:s [];;

(* cljs hiccup renders plain strings as bare DOM text nodes — the text
   kind is the component equivalent *)
let bare_text (s : string) : t = text ~value:s [];;

let highlight_el ~key ~query label : t =
  if label = "" || query = "" then bare_text label
  else if String.contains query ' ' then (
    let words =
      List.filter (fun w -> w <> "") (String.split_on_char ' ' query)
    in
    let rec loop i words offset acc =
      match words with
      | [] ->
          let rest_len = String.length label - offset in
          let rest = String.sub label offset rest_len in
          List.rev (text_span ~key:("r" ^ string_of_int i) rest :: acc)
      | w :: ws -> (
          match I18n.index_ci ~start:offset label w with
          | Some j ->
              let hit_len = String.length w in
              loop (i + 2) ws (j + hit_len)
                (mark_el ~key:("m" ^ string_of_int (i + 1))
                   (String.sub label j hit_len)
                 :: text_span ~key:("b" ^ string_of_int i)
                      (String.sub label offset (j - offset))
                 :: acc)
          | None ->
              let rest_len = String.length label - offset in
              let rest = String.sub label offset rest_len in
              List.rev (text_span ~key:"x" rest :: acc))
    in
    text ~key (loop 0 words 0 []))
  else
    match I18n.index_ci label query with
    | Some i ->
        let before = String.sub label 0 i in
        let hit = String.sub label i (String.length query) in
        let after =
          String.sub label (i + String.length query)
            (String.length label - i - String.length query)
        in
        text ~key
          ((if before = "" then [] else [ text_span ~key:"b" before ])
          @ [ mark_el ~key:"m" hit ]
          @ if after = "" then [] else [ text_span ~key:"a" after ])
    (* cljs falls through to the multi-word branch on no match, so the
       label lands in a span inside a span.m-0 wrapper *)
    | None -> text ~key [ text_span ~key:"x" label ]
;;

(* cljs block-title-with-icon: an entity icon wraps the (highlighted)
   title in a gap-1 row; the icon renders at size 14 like ui/icon.
   New-tag/new-page rows render the raw title (cljs skips highlight
   for the New-* prefix) *)
let node_title_el ~key ~query (it : S.ac_item) : t =
  let hl =
    if String.length it.S.ai_key >= 4
       && String.sub it.S.ai_key 0 4 = "new:"
    then bare_text it.S.ai_label
    else highlight_el ~key:"hl" ~query it.S.ai_label
  in
  match it.S.ai_title_icon with
  | Some ic ->
      row ~key ~style_class:"icon-cp-container" ~cross:`center
        ~gap:4
        [ icon ~key:"ti" ~name:(Icons.app_ref_of_id ic) ~point_size:14
            ~style_class:"ui__icon" []
        ; hl ]
  | None -> hl
;;

(* cljs node-render icon slot: the h-5 wrap is always present for
   non-db-tag popups, empty when the node has no icon *)
let node_icon_slot ~key (it : S.ac_item) : t =
  row ~key ~style_class:"ls-ac-node-icon" ~cross:`center ~height:20
    ~opacity:0.5 ~margin_right:4
    ~data_attrs:[ ("style", "flex-shrink:0") ]
    (match it.S.ai_node_icon with
     | Some (icn, true) ->
         [ row ~key:"cp" ~style_class:"icon-cp-container"
             ~cross:`center ~foreground:"inherit"
             [ Icon_picker.icon_el ~key:"ni" ~size:14. ~cls:"ui__icon" icn ] ]
     | Some (icn, false) ->
         [ Icon_picker.icon_el ~key:"ni" ~size:14. ~cls:"ui__icon" icn ]
     | None -> [])
;;

(* cljs node-render: div.flex.flex-col > [.text-xs.opacity-70.mb-1
   breadcrumb] + div.flex.flex-row.items-start > [icon-slot] + title *)
let ac_node_label_el (v : S.view) (it : S.ac_item) : t =
  let db_tag =
    match v.S.ac with
    | Some a -> a.S.kind = S.Tag_search
    | None -> false
  in
  let query =
    match v.S.ac with
    | Some a -> fst (S.displayed_results a)
    | None -> ""
  in
  column ~key:"node" ~style_class:"ls-ac-node" ~min_width:0
    ((* cljs node-render mounts the .text-xs.opacity-70.mb-1 breadcrumb
        div whenever the entity qualifies (Some _ here; "" renders the
        empty div — its content height plus mb-1 is what pushes tag
        items to 36px) *)
      (match it.S.ai_breadcrumb with
       | Some "" ->
           [ box ~key:"bc" ~style_class:"ls-ac-bc" ~min_width:0
               ~opacity:0.7 ~margin_bottom:4 ~margin_left:3 [] ]
       | Some bc ->
           [ box ~key:"bc" ~style_class:"ls-ac-bc" ~min_width:0
               ~opacity:0.7 ~margin_bottom:4 ~margin_left:3
               [ text ~key:"b" ~font_size:"0.75rem"
                   ~style_class:
                     "breadcrumb block-parents \
                      breadcrumb--search-result"
                   ~value:bc [] ] ]
       | None -> [])
    @ [ row ~key:"row" ~style_class:"ls-ac-node-row" ~cross:`start
          ~min_width:0
          ((if db_tag then [] else [ node_icon_slot ~key:"ic" it ])
          @ [ node_title_el ~key:"ti" ~query it ]) ])
;;

(* cljs item-render: div[title?|has-help] > (icon+strong.font-normal |
   bare text), with a trailing glyph when the command has help. *)
let ac_label_el ~chosen (v : S.view) (it : S.ac_item) : t =
  if Option.exists (fun ac -> ac.S.kind = S.Emoji_search) v.S.ac then
    row ~cross:`center ~gap:8
      [ Logseq_emoji.el ~name:it.ai_key (); text ~value:it.ai_label [] ]
  else if it.S.ai_node then ac_node_label_el v it
  else (
    let txt =
      match it.S.ai_info with
      | Some info -> it.S.ai_label ^ {js| — |js} ^ info
      | None -> it.S.ai_label
    in
    let label =
      match it.S.ai_icon with
      | Some ic ->
          let glyph = icon ~key:"icn" ~name:(Icons.name_ref ic) ~point_size:18
              ~style_class:"ui__icon" [] in
          let glyph, foreground =
            match v.S.ac with
            | Some { S.kind = S.Slash; _ } ->
                (* Master shifts the Query function glyph right within its slot. *)
                let inset = if ic = "queryCode" then 1 else 0 in
                ( box ~key:"slot" ~style_class:"ls-ac-slash-icon"
                    ~margin_left:inset ~margin_right:(1 - inset)
                    ~opacity:(reactive (fun selected -> if selected then 1. else 0.7) chosen)
                    [ glyph ]
                , Some Menu_item.menu_link_foreground )
            | _ -> glyph, None
          in
          row ~key:"ic" ~style_class:"ls-ac-ic" ~cross:`center ~gap:4
            ~min_width:0 ?foreground
            [ glyph; text ~key:"s" ~value:txt [] ]
      (* no-icon commands render the label as a bare text node *)
      | None -> text ~key:"t" ~value:txt []
    in
    if it.S.ai_help then
      row ~key:"lbl" ~main:`space_between ~cross:`center ~min_width:0
        ~foreground:Menu_item.menu_link_foreground [ label; ac_help_el ]
    else
      box ~key:"lbl" [ label ])
;;

let ac_item_el ~key (st : S.t) (item_sig : S.ac_item Signal.signal) : t =
 Lui_elements.scoped (fun context ->
  (* own the derivation: unowned map2 leaves a live subscriber on the
     shared view signal after the item unmounts *)
  let pair =
    Logseq_el.own context
      (Signal.map2
         (fun (it : S.ac_item) (v : S.view) -> (it, v))
         item_sig (Signal.value st.S.vs))
  in
  let chosen =
    Logseq_el.own context
      (Signal.map
         (fun (it, v) ->
           match v.S.ac with
           | Some ac -> ac.S.chosen = it.S.ai_idx
           | None -> false)
         pair)
  in
  (box ~key ~style_class:"menu-link-wrap"
    [ (* cljs/e2e contract: a.menu-link[#ac-<idx>].chosen — a real
         anchor (menu_item kind emits a non-anchor node); the recipe
         paints .menu-link chrome inline and flips .chosen + the
         selected background off the shared view signal *)
      Menu_item.menu_link ~key:"lnk"
        ~id:("ac-" ^ string_of_int (Signal.get item_sig).S.ai_idx)
        ?title:(Signal.get item_sig).S.ai_title
        ~on_click:(fun () ->
          S.apply_index st (Signal.get item_sig).S.ai_idx)
        ~chosen_bg:Menu_item.ac_chosen_bg
        ~chosen_signal:chosen
        [ box ~key:"flex1" ~grow:1. ~min_width:0
            [ reactive
                ~equal:(fun (a : S.ac_item * S.view) (b : S.ac_item * S.view) ->
                  let ai, av = a and bi, bv = b in
                  ai.S.ai_label = bi.S.ai_label
                  && ai.S.ai_info = bi.S.ai_info
                  && ai.S.ai_title = bi.S.ai_title
                  && ai.S.ai_help = bi.S.ai_help
                  && ai.S.ai_icon = bi.S.ai_icon
                  && ai.S.ai_node = bi.S.ai_node
                  && ai.S.ai_node_icon = bi.S.ai_node_icon
                  && ai.S.ai_title_icon = bi.S.ai_title_icon
                  && ai.S.ai_breadcrumb = bi.S.ai_breadcrumb
                  && (match av.S.ac, bv.S.ac with
                      | Some x, Some y ->
                          x.S.kind = y.S.kind && fst (S.displayed_results x) = fst (S.displayed_results y)
                      | None, None -> true
                      | _ -> false))
                (fun (it, v) -> ac_label_el ~chosen v it)
                pair
            ]
        ]
    ]))
;;

let ac_empty_placeholder (v : S.view) : t =
  let label =
    match v.S.ac with
    | Some { kind = S.Page_ref; _ } ->
        U.t "editor/search-for-node"
    | Some { kind = S.Tag_search; _ } -> U.t "editor/search-for-tag"
    | Some { kind = S.Template_search; _ } ->
        U.t "editor/search-template-placeholder"
    | _ -> U.t "editor/block-search"
  in
  text ~key:"ac-empty" ~style_class:"ls-ac-empty"
    ~padding_vertical:8 ~padding_horizontal:16 ~font_size:"0.875rem"
    ~foreground:
      "var(--lx-gray-10, var(--ls-secondary-text-color, \
         hsl(var(--muted-foreground))))"
    ~value:label []
;;

(* cljs ui/auto-complete groups slash items by :group — each group is a
   bare <div> wrapping its .ui__ac-group-name header plus all its items;
   a leading group-less run (and non-grouped popups) stay unwrapped *)
type ac_group = {
  g_key : string;
  g_hdr : string option;
  g_items : S.ac_item list;
}

let ac_groups items =
  let flush acc hdr xs =
    if xs = [] then acc else (hdr, List.rev xs) :: acc
  in
  let rec go acc hdr xs items =
    match items with
    | [] -> List.rev (flush acc hdr xs)
    | it :: rest -> (
        match it.S.ai_hdr with
        | Some _ -> go (flush acc hdr xs) it.S.ai_hdr [ it ] rest
        | None -> go acc hdr (it :: xs) rest)
  in
  List.map
    (fun (hdr, xs) ->
      { g_key = (match hdr with Some h -> "g:" ^ h | None -> "g:lead")
      ; g_hdr = hdr
      ; g_items = xs })
    (go [] None [] items)
;;


(* Every rendered field of an item feeds the group key, so a content
   change remounts the whole group (rows stay static; chosen/highlight
   still update live through the per-item view signals). Nested keyed
   inside a keyed mount raced the DOM batch ("unknown DOM node"). *)
let ac_item_fp (it : S.ac_item) =
  let o = Option.value ~default:"-" in
  Printf.sprintf "%s|%s|%d|%b|%b|%s|%s|%s|%s" it.S.ai_key it.S.ai_label
    it.S.ai_idx it.S.ai_help it.S.ai_node
    (o it.S.ai_icon) (o it.S.ai_title) (o it.S.ai_breadcrumb)
    (o it.S.ai_info)

let ac_item_static (st : S.t) (it : S.ac_item) : t =
 Lui_elements.scoped (fun context ->
  let item_sig = Signal.constant context.Lui_ui.ui_scheduler it in
  (ac_item_el ~key:("ai-" ^ it.S.ai_key) st item_sig))

(* cljs mounts ungrouped items directly under #ui__ac-inner and wraps a
   headed group (header + items) in one bare <div>; keyed units mirror
   that — one keyed node per bare item or per group *)
type ac_unit =
  | AItem of S.ac_item
  | AGroup of ac_group

let ac_inner (st : S.t) : t =
 Lui_elements.custom (fun context parent ->
  (* the empty state is a sentinel keyed item *)
  let units_sig =
    Logseq_el.own context
      (Signal.map
         (fun (v : S.view) ->
           match v.S.ac with
           | Some a -> (
               match snd (S.displayed_results a) with
               | [] -> [ AItem S.empty_item ]
               | xs ->
                   List.concat_map
                     (fun g ->
                       match g.g_hdr with
                       | Some _ -> [ AGroup g ]
                       | None -> List.map (fun it -> AItem it) g.g_items)
                     (ac_groups xs))
           | None -> [])
         (Signal.value (st.S.vs)))
  in
  let unit_key u =
    match u with
    | AItem it -> "i:" ^ ac_item_fp it
    | AGroup g ->
        "g:" ^ g.g_key ^ "|"
        ^ String.concat "," (List.map ac_item_fp g.g_items)
  in
  let row (it : S.ac_item) =
    if it.S.ai_key = S.empty_key then ac_empty_placeholder (S.get st)
    else ac_item_static st it
  in
  let max_height_sig =
    Logseq_el.own context
      (Signal.map
         (fun (v : S.view) ->
           match v.S.ac with
           | Some ({ anchor = Some anchor; _ } as a) ->
               let avail =
                 match a.S.flip with
                 | Some (_, avail') -> avail'
                 | None ->
                     Ui_services.dom_viewport_height () -. anchor.top -. 5.
               in
               int_of_float
                 (S.ac_height_limit a.S.kind
                    ~flipped:(Option.is_some a.S.flip) avail)
           | _ -> 0)
         (Signal.value st.S.vs))
  in
  let node =
    Lui_elements.mount context ?parent (scroll ~key:"ac-inner" ~accessibility_identifier:"ui__ac-inner"
      ~style_class:"hide-scrollbar"
      ~data_attrs:
        [ ("style", "position:relative;-webkit-overflow-scrolling:touch") ]
      [ column ~key:"ac-col" ~accessibility_identifier:"ui__ac-items"
          [ keyed ~source:units_sig ~key:unit_key ~cmp:Stdlib.compare
              ~mount:(fun u_sig ->
            (* the key fingerprints the unit fully, so sampling once is
               stable *)
            match Signal.sample u_sig with
            | AItem it -> row it
            | AGroup g ->
                box ~key:("grp" ^ g.g_key)
                  (text ~key:"ghdr"
                     ~style_class:"ui__ac-group-name" ~padding_horizontal:8
                     ~padding_vertical:6
                     ~font_size:"0.75rem" ~line_height:"1rem" ~font_weight:600
                     ~letter_spacing:0.5
                     ~foreground:"hsl(var(--muted-foreground))"
                     ~value:(String.uppercase_ascii (Option.value ~default:"" g.g_hdr))
                     []
                   :: List.map row g.g_items)) ] ])
  in
  ignore (Ui_parts.standard_kind context node);
  Lui_ui.int_property_signal context node P.MaxHeight max_height_sig;
  node)
;;

(* Popover available-height is a validated nonnegative layout contract.
   Anchors can transiently sit outside the viewport before collision
   measurement flips the popup; clamp those measurements instead of
   crashing the host. *)
let available_below ?(inset = 5.) y =
  Float.max 0. (Ui_services.dom_viewport_height () -. y -. inset)

let tag_search_hints () =
  let hint (command, label) =
    match Keymap_data.bindings command with
    | [] -> None
    | first :: _ ->
        let binding = Keymap_data.binding_of_data ~mac:(Ui_services.env_is_mac ()) first in
        Some (row ~key:command ~cross:`center ~gap:6
          [ Settings_shortcuts.keymap_binding ~key:"keys" binding
          ; text ~key:"label" ~value:label [] ])
  in
  Ui_components.with_props
    [ Ui_components.Prop.font_size "0.875rem"
    ; Ui_components.Prop.line_height "20px" ]
    (row ~key:"ac-hint" ~style_class:"ls-tag-search-hint"
       ~cross:`center ~flex_wrap:`wrap ~gap:16 ~opacity:0.5
       ~margin_vertical:8 ~padding_horizontal:4
       (List.filter_map hint
          [ "auto-complete/complete", U.t "editor/add-tag-hint"
          ; "auto-complete/meta-complete", U.t "editor/display-tag-inline-hint" ]))

(* cljs shui composed-popup bakes popup-transition-class into the
   PopoverContent classes; LUI authors them as rules on
   .ui__popover-content et al. (lui-overlay.css), so the emit side only
   carries the semantic class. `flip` = (top, avail) when the popup
   measured too tall for the space below and moved above the caret
   (base-ui avoidCollisions; positioner flips data-side to top) *)

let ac_popover (st : S.t) : t =
  (* signals are built inside the mount closure: if_ unmounts dispose any
     derived signal bound under that scope, so an eagerly-created map would
     throw "cannot observe a disposed signal" on the next mount *)
 Lui_elements.scoped (fun context ->
  let vs = (Signal.value (st.S.vs)) in
  let viewport_height = Signal.state context.Lui_ui.ui_scheduler
    (Ui_services.dom_viewport_height ()) in
  let stop_resize = (Ui_services.get ()).dom.subscribe_window_event "resize" (fun _ ->
    Runtime.signal_set viewport_height (Ui_services.dom_viewport_height ());
    match (S.get st).S.ac with
    | Some a -> S.measure_ac ~retries:0 st a.S.kind
    | None -> ()) in
  Signal.on_dispose context.Lui_ui.ui_scope stop_resize;
  (* cljs PopoverContent: ui__popover-content + card + transition
     classes. Master mounts #ui__ac around the autocomplete list only;
     the tag hints are siblings of #ui__ac, so probes
     of #ui__ac do not see the hint text. The .ui__popover-content content
     node is an inner box because the overlay CSS keys
     [data-editor-popup-ref]/[data-side] on that class. *)
  (Ui_components.with_props [ Ui_components.card_shadow ]
   (popover ~transition:Ui_components.popover_transition ~key:"ac-pop"
     ~background:"transparent" ~border_width:0 ~padding:0 ~corner_radius:6
     ~target:(reactive
             (fun (v : S.view) ->
               match v.S.ac with
               | Some ({ anchor = Some anchor; _ } as a) ->
                   let x = Option.value a.S.flipx ~default:anchor.left in
                   let y =
                     match a.S.flip with
                     | Some (top', _) -> top'
                     | None -> anchor.top
                   in
                   (match a.S.editor with
                    | Some { Editor_state.scope = "quick-add"; _ } ->
                        At_target { x; y; owner = "quick-add" }
                    | Some editor ->
                        At_target { x; y; owner = "editor-edit-block-" ^ editor.Editor_state.uuid }
                    | None when Option.is_some a.S.title_editor ->
                        At_target { x; y; owner = "editor-edit-block-" ^ a.S.auuid }
                    | None -> At (x, y))
               | _ -> At (0., 0.))
             vs)
     ~available_height:(reactive
       (fun (v : S.view) height ->
         match v.S.ac with
         | Some {S.flip=Some (_, available); _} -> Float.max 0. available
         | Some { anchor = Some anchor; _ } -> Float.max 0. (height -. anchor.top -. 5.)
         | _ -> 0.)
       vs (Signal.value viewport_height))
     ~on_dismiss:(fun _ -> S.dismiss_ac st)
     [ Ui_parts.class_signal vs
         (fun (v : S.view) ->
           "ui__popover-content "
           ^ (match v.S.ac with
              | Some a -> S.ac_class_of_kind a.S.kind
              | None -> ""))
         (Ui_parts.int_prop P.WidthValue
            (* cljs page-search/commands cards are fixed-width
               (width:288px / width:512px + vw clamp) — the style
               data_attr reaches web only, so carry the same width as
               a typed prop for hosts that lay the box out themselves *)
            ~value:(reactive
              (fun (v : S.view) ->
                match v.S.ac with
                | Some { S.kind = S.Slash | S.Emoji_search; _ } -> 288
                | _ -> 512)
              vs)
          (box ~key:"ac-c"
            ~data_attrs_signal:
              (Logseq_el.own context
                 (Signal.map
                    (fun (v : S.view) ->
                      match v.S.ac with
                      | Some a ->
                          [ ("data-open", "")
                          ; ( "data-side"
                            , (match a.S.flip with
                               | Some _ -> "top"
                               | None -> "bottom") )
                          ; ( "data-align"
                            , (match a.S.flipx with
                               | Some _ -> "end"
                               | None -> "start") )
                          ; ("tabindex", "-1")
                          ; ("data-base-ui-focusable", "")
                          ; ("role", "dialog")
                          ; ("data-state", "open")
                          ; ( "data-editor-popup-ref"
                            , S.popup_ref_of_kind a.S.kind )
                          ; ( "style"
                            , (match a.S.kind with
                               | S.Slash | S.Emoji_search -> "width:288px"
                               | _ ->
                                   "width:512px;max-width:calc(100vw \
                                    - 16px)")
                              ) ]
                      | None -> [])
                    vs))
            ~padding:6 ~border_width:1 ~border_color:"hsl(var(--border))"
            ~background:"hsl(var(--popover))" ~corner_radius:6
            [ (* cljs: #ui__ac wraps only the autocomplete list *)
              box ~key:"ac-root" ~accessibility_identifier:"ui__ac"
                [ ac_inner st ]
            ; if_ ~test:(reactive
                (fun (v : S.view) ->
                  match v.S.ac with
                  | Some { kind = S.Tag_search; title_editor = None; query; _ } ->
                      let name = String.trim query in
                      name <> "" && String.lowercase_ascii name <> "page"
                  | _ -> false)
                vs)
                (scoped (fun _ -> tag_search_hints ()))
            ]))
     ])))
;;

(* -- context menu ---------------------------------------------------- *)

let run_cm_item st l = S.run_cm_item st l
let run_cm_color st l = S.run_cm_color st l
let run_cm_heading st l = S.run_cm_heading st l
;;

let cm_highlighted key (v : S.view) =
  match v.S.cm with
  | Some cm -> cm.S.highlighted = Some key
  | None -> false

let cm_item_attrs key attrs v =
  let highlighted = cm_highlighted key v in
  ("role", "menuitem") :: ("tabindex", if highlighted then "0" else "-1")
  :: (if highlighted then ("data-highlighted", "") :: attrs else attrs)

let cm_item_background key v =
  if cm_highlighted key v then "hsl(var(--muted))"
  else "transparent"

let cm_item_id ~sub idx = function
  | S.Ci_sub _ when not sub -> "cm-sub-" ^ string_of_int idx
  | _ -> (if sub then "cm-sub-item-" else "cm-item-") ^ string_of_int idx

let focus_cm_item st ~sub idx item =
  S.highlight_cm st (Some (if sub then S.Sub_item idx else S.Main_item idx));
  Option.iter
    (fun it ->
      it.Ui_services.focus ();
      it.Ui_services.scroll_into_view_nearest ())
    (Ui_services.dom_by_id (cm_item_id ~sub idx item))

(* the sub-open routine is defined next to cm_open_sub_at far below;
   the sub-trigger's press handler goes through this ref so the row
   can stay above it in the file *)
let cm_press_open_ref : (S.t -> Ui_services.el -> unit) ref =
  ref (fun _st _trg -> ())

type cm_hover_state =
  { timer : int option ref
  ; leave_point : (float * float) option ref
  }

let cm_hover_cancellers : (S.t * (unit -> unit)) list ref = ref []

let cm_cancel_pending st =
  match List.find_opt (fun (owner, _) -> owner == st) !cm_hover_cancellers with
  | Some (_, cancel) -> cancel ()
  | None -> ()

let cm_close_sub ?restore_trigger st =
  cm_cancel_pending st;
  S.close_cm_sub ?restore_trigger st

let close_cm_with ~keep_selection st =
  cm_cancel_pending st;
  let opened = (S.get st).S.cm <> None in
  S.close_cm st;
  if opened && not keep_selection then Editor_actions.clear_selection ()

let close_cm st = close_cm_with ~keep_selection:false st

let dismiss_cm st cm =
  S.restore_cm_focus ();
  close_cm_with ~keep_selection:cm.S.multi st

let cm_page_target_props uuid =
  match Properties_state.primed_area (Properties_state.page_area_key uuid) with
  | None -> None
  | Some data -> Some (data.owner_bg_color, data.owner_heading)
;;

let cm_target_props (st : S.t) =
  match (S.get st).S.cm with
  | Some cm ->
      let uuids =
        if cm.S.multi then Editor_actions.selected_uuids ()
        else [ cm.S.block_id ]
      in
      List.map
        (fun uuid ->
          match Editor_state.find uuid with
          | Some b -> Some (b.Model.block_bg_color, b.Model.block_heading)
          | None -> cm_page_target_props uuid)
        uuids
  | None -> []
;;

let uniform_target_value f targets =
  match targets with
  | [] -> None
  | first :: rest -> (
      match first with
      | None -> None
      | Some first ->
          let value = f first in
          if
            List.for_all
              (function
                | Some target -> f target = value
                | None -> false)
              rest
          then Some value
          else None)
;;

let cm_color_state st = uniform_target_value fst (cm_target_props st);;

let cm_heading_state st = uniform_target_value snd (cm_target_props st);;

let cm_heading_selected current value =
  match current with
  | None -> false
  | Some current -> (
      match value, current with
      | "auto", Some `Auto -> true
      | "none", None -> true
      | _, Some (`Level level) -> int_of_string_opt value = Some level
      | _ -> false)
;;

let cm_color_row (st : S.t) : t =
  (* tailwind <color>-500 paints the web swatch dot; the --color-*
     vars aren't defined on the native host so the concrete values
     carry the same paint *)
  let current = cm_color_state st in
  let swatch c =
    let hex = S.color_hex c in
    Ui_components.with_props
      [ Ui_components.Prop.selected_background "var(--lx-select-active-bg)" ]
      (Ui_components.color_swatch ~key:("color-" ^ c) ~size:30
         ~style_class:"ls-cm-swatch" ~background:"transparent"
         ~label:(U.t ("color/" ^ c))
         ~selected:(current = Some (Some c))
         ~on_press:(fun _ -> run_cm_color st c)
         [ box ~key:"bg" ~style_class:"heading-bg" ~width:20 ~height:20
             ~corner_radius:9999 ~background:hex [] ])
  in
  let remove =
    Ui_components.with_props
      [ Ui_components.Prop.selected_background "var(--lx-select-active-bg)" ]
      (Ui_components.color_swatch ~key:"color-rm" ~size:30
         ~style_class:"ls-cm-swatch" ~background:"transparent"
         ~label:(U.t "ui/remove-background")
         ~selected:(current = Some None)
         ~on_press:(fun _ -> run_cm_color st "")
         [ row ~key:"bg" ~style_class:"heading-bg remove" ~width:20
             ~height:20 ~corner_radius:9999 ~main:`center ~cross:`center
             ~border_width:1
             ~border_color:"var(--lx-gray-07, hsl(var(--border)))"
             [ box ~key:"line" ~width:8 ~height:1 ~corner_radius:1
                 ~background:"var(--lx-gray-09, hsl(var(--foreground)))" [] ] ])
  in
  row ~key:"colors" ~style_class:"ls-cm-colors" ~main:`space_between
    ~cross:`center ~padding_vertical:1 ~padding_horizontal:8
    [ row ~key:"colors-row" ~style_class:"ls-cm-colors-row"
        ~main:`space_between ~cross:`center ~grow:1.
        (List.map swatch S.colors @ [ remove ]) ]
;;

(* shui button :ghost :icon + to-heading-button; the ghost/size styles
   live in lui-overlay.css (to-heading-button). The cljs menu-heading
   literal-comma class quirk is dropped — it is unreachable CSS *)
let cm_heading_btn (st : S.t) current key title value icn : t =
  Ui_components.with_props
    [ Ui_components.Prop.cursor `pointer
    ; Ui_components.Prop.selected_background "var(--lx-select-active-bg)" ]
    (Ui_components.button ~text:"" ~key ~variant:`ghost ~main:`center ~cross:`center ~padding_horizontal:4 ~width:30 ~height:30
       ~style_class:"ls-cm-heading-btn"
       ~label:title
       ~selected:(cm_heading_selected current value)
       ~on_press:(fun _ -> run_cm_heading st value)
       [ icn ])
;;

(* ui.cljs menu-heading: h-1..h-6 font icons, h-auto/heading-off ext icons *)
let cm_heading_row (st : S.t) : t =
  let current = cm_heading_state st in
  let hs =
    List.init 6 (fun i ->
        let n = string_of_int (i + 1) in
        cm_heading_btn st current ("h-" ^ n) (U.tf "editor/heading" [ n ]) n
          (icon ~key:"ic" ~name:(Icons.name_ref ("h-" ^ n)) ~point_size:18
             ~style_class:"ui__icon" []))
  in
  (* Match the ordinary menu rows' 32px height and horizontal inset;
     the 30px glyph buttons supply the row's vertical content. *)
  row ~key:"headings" ~style_class:"ls-cm-headings"
    ~main:`space_between ~cross:`center
    ~padding_vertical:1 ~padding_horizontal:8
    [ row ~key:"headings-row" ~style_class:"ls-cm-headings-row"
        ~main:`space_between ~cross:`center ~grow:1.
        (hs
        @ [ cm_heading_btn st current "h-auto" (U.t "editor/auto-heading") "auto"
              (icon ~key:"ic" ~name:(Icons.name_ref "h-auto") ~point_size:18
                 ~style_class:"ui__icon" [])
          ; cm_heading_btn st current "h-rm" (U.t "editor/remove-heading")
              "none"
              (icon ~key:"ic" ~name:(Icons.name_ref "heading-off") ~point_size:18
                 ~style_class:"ui__icon" []) ]) ]
;;

(* shui/shortcut root for :combo (binding has "+") and :separate styles —
   row kinds + Ui_components keycaps like cmdk_view; a text/box nest
   stacked the keycaps vertically over the item label. *)
let cm_menu_item_gap = 4

let cm_shortcut_el (binding, caps) : t =
  let combo = String.contains binding '+' in
  let cells =
    List.concat
      (List.mapi
         (fun i cap ->
           (if combo && i > 0 then
              [ Ui_components.keycap_separator
                  ~key:("sep" ^ string_of_int i) ]
            else [])
           @ [ Ui_components.keycap
                 ~key:("k" ^ string_of_int i)
                 ~boxed:(not combo) ~glow:true ~min_slot:20
                 ~value:(cap) ])
         caps)
  in
  Ui_components.with_props [Ui_components.Prop.padding_left 8]
    (row ~key:"sc" ~style_class:"ls-cm-sc" ~main:`end_ ~cross:`center ~grow:1.
       ~min_height:21
       [ (if combo then
            Ui_components.shortcut_combo ~key:"sc-box" ~glow:true cells
          else
            Ui_components.shortcut_separate ~key:"sc-box" ~glow:false cells)
       ])

let cm_item_cls = "ui__dropdown-menu-item"
;;

(* This menu owns keyboard and pointer highlighting. Focus can stay on
   the submenu trigger while the pointer has moved to another row. *)
let cm_row =
  Lui_elements.menu_item ~main:`start ~padding_horizontal:8 ~padding_vertical:6
    ~corner_radius:4 ~variant:`ghost ~foreground:"inherit"

let cm_item_chrome element =
  Ui_components.with_props [Ui_components.Prop.line_height "20px"]
    element
;;

let cm_item_el (st : S.t) (entry_sig : (int * S.cm_item) Signal.signal) : t =
 Lui_elements.scoped (fun context ->
  let idx = fst (Signal.get entry_sig) in
  let vs = Signal.value st.S.vs in
  (* keyed mounts run with parent=None, so the entry point must be a real
     node — wrap the dynamic branch in a box *)
  (box ~key:"cm-entry"
    [ reactive
      (function
      | S.Ci_sep ->
          box ~key:"sepw" ~opacity:0.8 ~margin_horizontal:(-4)
            [ Menu_item.separator ~key:"sep" ~mv:4 ~mh:0 () ]
      | S.Ci_colors -> cm_color_row st
      | S.Ci_headings -> cm_heading_row st
      | S.Ci_sub (label, _sub) ->
          (* opens on hover — cm_hover finds it by data-cm-sub (the
             attrs whitelist rejects a bare id). The press handler
             doubles as click-to-open and, just as importantly, marks
             the row interactive so hit-testing reaches it — without
             it the row is hit-transparent and hover can never fire *)
          cm_item_chrome
            (Ui_components.with_props [Ui_components.Prop.accessibility_label label]
            (cm_row ~key:"sub"
            ~style_class:"ui__dropdown-menu-sub-trigger"
            ~accessibility_identifier:("cm-sub-" ^ string_of_int idx)
            ~background:(reactive (cm_item_background (S.Main_item idx)) vs)
            ~gap:0
            ~data_attrs:(reactive (cm_item_attrs (S.Main_item idx)
              [ ("data-cm-sub", string_of_int idx)
              ; ("data-cm-item", string_of_int idx) ]) vs)
            ~on_press_detail:(fun ev ->
              match ev with
              | d -> (
                  match
                    Option.bind (Ui_services.dom_element_at d.x d.y)
                      (fun hit ->
                        hit.Ui_services.closest "[data-cm-sub]")
                  with
                  | Some trg -> !cm_press_open_ref st trg
                  | None -> ()))
            [ Menu_item.submenu_content ~label ]))
      | S.Ci_item (label, scut, cmd) ->
          cm_item_chrome (cm_row ~key:"item" ~style_class:cm_item_cls
            ~gap:cm_menu_item_gap
            ~accessibility_identifier:("cm-item-" ^ string_of_int idx)
            ~background:(reactive (cm_item_background (S.Main_item idx)) vs)
            ~data_attrs:(reactive (cm_item_attrs (S.Main_item idx)
              [ ("data-cm-item", string_of_int idx) ]) vs)
            ~on_press:(fun _ -> run_cm_item st cmd)
            ~text:label
            (match scut with
             | Some s -> [ cm_shortcut_el s ]
             | None -> [])))
        (Logseq_el.own context (Signal.map snd entry_sig)) ]))
;;

let cm_sub_item_el (st : S.t) idx (it : S.cm_item) : t =
  match it with
  | S.Ci_item (label, scut, cmd) ->
      cm_item_chrome (cm_row ~key:"sub-item" ~style_class:cm_item_cls
        ~gap:cm_menu_item_gap
        ~accessibility_identifier:("cm-sub-item-" ^ string_of_int idx)
        ~background:(reactive (cm_item_background (S.Sub_item idx)) (Signal.value st.S.vs))
        ~data_attrs:(reactive (cm_item_attrs (S.Sub_item idx)
          [ ("data-cm-sub-item", string_of_int idx) ]) (Signal.value st.S.vs))
        ~on_press:(fun _ -> run_cm_item st cmd)
        ~text:label
        (match scut with
         | Some s -> [ cm_shortcut_el s ]
         | None -> []))
  | _ -> spacer ~key:"x" []
;;

(* Menu and picker children remain in the parent popover tree so popup
   dismissal and Escape follow the nested layer ownership. *)
let cm_submenu_target idx : Lui_elements.popover_target =
  Anchor { side = `right; source = Target ("cm-sub-" ^ string_of_int idx)
         ; align = `start
         ; offset = Ui_components.nested_menu_side_offset ~parent_padding:4
         ; align_offset = (-4.) }

let block_menu_width = 280
let picker_border = 1
let picker_gutter = 8.

(* The block menu is centered on cx until it reaches the viewport gutter.
   Pick an axis that preserves a full grid row. LUI handles the flip and
   height constraint relative to the live trigger on that axis. *)
let cm_picker_target idx cx viewport =
  let menu_width = float_of_int block_menu_width in
  let menu_gutter = 5. and gap = 4. in
  let side_room =
    Float.min (viewport -. menu_width -. menu_gutter)
      (Float.max cx (viewport -. cx) -. menu_width /. 2.)
  in
  let panel_width = float_of_int (Icon_picker.picker_width + 2 * picker_border) in
  if side_room >= panel_width +. gap +. picker_gutter then cm_submenu_target idx
  else
    Anchor { side = `below; source = Target ("cm-sub-" ^ string_of_int idx)
           ; align = `start; offset = gap; align_offset = 0. }

let block_picker_targets ~multi uuid =
  let has_icon (block : Model.block) = Option.is_some block.block_icon in
  if multi then
    let selection = Editor_actions.selected_snapshot () in
    selection.uuids, List.exists has_icon selection.blocks
  else
    [uuid], Option.exists has_icon (Editor_state.find uuid)

let cm_sub_el (st : S.t) (idx : int) (cx, y)
    (block_id : string) (multi : bool) (sub : S.cm_sub) : t =
  match sub with
  | S.Sub_menu items ->
      Ui_components.menu_surface
        (popover ~transition:Ui_components.popover_transition ~key:"cm-sub"
           ~target:(cm_submenu_target idx)
           ~role:`menu ~min_width:128 ~min_height:0
           ~accessibility_identifier:"block-context-submenu"
           ~available_height:(available_below y)
           ~style_class:"ui__dropdown-menu-sub-content"
           ~data_attrs:[ ("tabindex", "-1"); ("data-keep-selection", "") ]
           ~on_appear:(fun _ ->
             match (S.get st).S.cm with
             | Some current when current.S.sub_open = idx
                                && current.S.sub_focus_first ->
                 List.find_mapi
                   (fun idx -> function
                     | (S.Ci_item _ | S.Ci_sub _) as item -> Some (idx, item)
                     | _ -> None)
                   items
                 |> Option.iter (fun (first, item) ->
                   focus_cm_item st ~sub:true first item);
                 S.disarm_cm_sub_focus st
             | _ -> ())
           ~on_dismiss:(fun _ -> cm_close_sub st)
           [ box ~key:"w" ~min_height:0
               (List.mapi (cm_sub_item_el st) items) ])
  | S.Sub_picker picker ->
      let uuids, has_icon = block_picker_targets ~multi block_id in
      let on_chosen choice =
        (match picker, choice with
         | S.Picker_icon, choice ->
             Page.set_icons uuids choice
         | S.Picker_emoji, Icon_picker.Emoji id ->
             List.iter (fun uuid -> Comments_view.toggle_reaction uuid id) uuids
         | S.Picker_emoji, _ -> ());
        close_cm st
      in
      Lui_elements.scoped (fun context ->
        let viewport = Ui_services.viewport_width_signal
            ~scheduler:context.ui_scheduler ~scope:context.ui_scope in
        Ui_components.with_props
          [ Ui_components.card_shadow; Ui_components.Prop.collision_padding picker_gutter ]
          (popover ~transition:Ui_components.popover_transition
             ~key:"cm-sub-picker" ~role:`dialog ~padding:0
             ~target:(reactive (cm_picker_target idx cx) viewport) ~min_height:0
             ~background:"hsl(var(--popover))"
             ~foreground:"hsl(var(--popover-foreground))"
             ~border_color:"hsl(var(--border))" ~border_width:picker_border ~corner_radius:6
             ~style_class:"ui__popover-content ls-icon-picker"
             ~data_attrs:
               [ ("data-keep-selection", "true")
               ; ("data-popup-owner", "block-context-menu") ]
             ~on_dismiss:(fun _ -> cm_close_sub st)
             [ row ~min_width:0 ~min_height:0 ~shrink:1.
                 [ Icon_picker.picker_view ~del:(picker = S.Picker_icon && has_icon)
                     ~emoji_only:(picker = S.Picker_emoji) ~on_chosen
                     ~close:(fun () -> cm_close_sub st) ] ]))
;;

(* Keep only values needed to position/apply a child so highlight changes
   do not remount an open picker. *)
let cm_sub_state (st : S.t)
    : (int * (float * float) * string * bool * S.cm_sub) option Signal.signal =
  Signal.map
    (fun (v : S.view) ->
      match v.S.cm with
      | Some m when m.S.sub_open >= 0 -> (
          let _, y = m.S.sub_xy in
          match List.nth_opt m.S.entries m.S.sub_open with
          | Some (S.Ci_sub (_, sub)) ->
              Some (m.S.sub_open, (m.S.cx, y), m.S.block_id, m.S.multi, sub)
          | _ -> None)
      | _ -> None)
    (Signal.value (st.S.vs))
;;

let cm_component_menu (st : S.t) : t =
 Lui_elements.scoped (fun _ ->
  let cm = Option.get (S.get st).S.cm in
  let choose_picker picker =
    let uuid = cm.S.block_id in
    close_cm st;
    Ui_services.dom_dispatch_json "ls:block-picker"
      (Json.Object
         [ "block", Json.String uuid
         ; "kind", Json.String
             (if picker = S.Picker_emoji then "emoji" else "icon") ])
  in
  let submenu key label children =
    dropdown_menu_trigger ~key ~text:label
      (Ui_components.dropdown_menu ~key:"submenu" children)
  in
  let rec entries items =
    List.mapi (fun i entry ->
      let key = "entry-" ^ string_of_int i in
      match entry with
      | S.Ci_sep -> dropdown_menu_divider ~key []
      | S.Ci_item (label, shortcut, command) ->
          let icon = S.icon_of_cmd command in
          Ui_components.dropdown_menu_item ~key ~text:label
            ?icon:(if icon = "" then None else Some (Icons.name_ref icon))
            ?shortcut_hint:(Option.map (fun (_, caps) -> String.concat " " caps) shortcut)
            ~on_press:(fun _ -> run_cm_item st command) []
      | S.Ci_sub (label, S.Sub_menu children) ->
          submenu key label (entries children)
      | S.Ci_sub (label, S.Sub_picker picker) ->
          Ui_components.dropdown_menu_item ~key ~text:label
            ~icon:(Icons.name_ref (if picker = S.Picker_emoji then "mood-smile" else "palette"))
            ~on_press:(fun _ -> choose_picker picker) []
      | S.Ci_colors ->
          let current = cm_color_state st in
          submenu key (U.t "property.built-in/background-color")
            (List.map (fun color ->
               Ui_components.dropdown_menu_item ~key:color ~text:(U.t ("color/" ^ color))
                 ~selected:(current = Some (Some color))
                 ~on_press:(fun _ -> run_cm_color st color) []) S.colors
             @ [ Ui_components.dropdown_menu_item ~key:"remove" ~text:(U.t "ui/remove-background")
                   ~selected:(current = Some None)
                   ~on_press:(fun _ -> run_cm_color st "") [] ])
      | S.Ci_headings ->
          let current = cm_heading_state st in
          submenu key (U.t "property.built-in/heading")
            (List.init 6 (fun i ->
               let heading = string_of_int (i + 1) in
               Ui_components.dropdown_menu_item ~key:heading ~text:(U.tf "editor/heading" [heading])
                 ~selected:(cm_heading_selected current heading)
                 ~on_press:(fun _ -> run_cm_heading st heading) [])
             @ [ Ui_components.dropdown_menu_item ~key:"auto" ~text:(U.t "editor/auto-heading")
                   ~selected:(cm_heading_selected current "auto")
                   ~on_press:(fun _ -> run_cm_heading st "auto") []
               ; Ui_components.dropdown_menu_item ~key:"remove" ~text:(U.t "editor/remove-heading")
                   ~selected:(cm_heading_selected current "none")
                   ~on_press:(fun _ -> run_cm_heading st "none") [] ]))
      items
  in
  (dropdown_menu_view (Ui_components.dropdown_menu ~key:"cm" ~target:(Menu_at (cm.S.cx, cm.S.cy))
    ~min_width:240 ~accessibility_identifier:"block-context-menu"
    ~on_dismiss:(fun _ -> close_cm st) (entries cm.S.entries))))
;;

let cm_popover (st : S.t) : t =
  (* see ac_popover: signals must be built per mount *)
 Lui_elements.scoped (fun context ->
  let entries_sig =
    Logseq_el.own context
      (Signal.map
         (fun (v : S.view) ->
           match v.S.cm with
           | Some m -> List.mapi (fun i e -> (i, e)) m.S.entries
           | None -> [])
         (Signal.value (st.S.vs)))
  in
  (* The shared menu surface keeps normal and tag menus flat; widths
     remain 280px and 240px respectively. *)
  let vs = (Signal.value (st.S.vs)) in
  (Ui_parts.class_signal vs
     (fun (v : S.view) ->
       "ui__dropdown-menu-content ls-context-menu-content"
       ^
       (match v.S.cm with
        | Some m -> if m.S.tag <> None then " ls-tag-menu" else ""
        | _ -> ""))
   (Ui_parts.int_prop P.WidthValue
           ~value:(reactive (fun (v : S.view) ->
             match v.S.cm with
             | Some m when m.S.tag <> None -> 240
             | _ -> block_menu_width) vs)
           (Ui_components.menu_surface
             (popover ~transition:Ui_components.popover_transition ~key:"cm" ~role:`menu ~min_width:128 ~min_height:0
              ~accessibility_identifier:"block-context-menu"
              ~on_appear:(fun _ ->
                match (S.get st).S.cm with
                | Some { S.entries; highlighted = Some (S.Main_item index); _ } ->
                    focus_cm_item st ~sub:false index (List.nth entries index)
                | Some { S.entries = (S.Ci_item (_, _, "edit-block") as item) :: _; _ } ->
                    focus_cm_item st ~sub:false 0 item
                | Some _ when not (Ui_services.env_component_menus ()) ->
                    Option.iter
                      (fun menu -> menu.Ui_services.focus ())
                      (Ui_services.dom_query ".ls-context-menu-content")
                | _ -> ())
              ~target:(reactive
                (fun (v : S.view) ->
                  match v.S.cm with
                  | Some m ->
                      let height = Float.max 1. (m.S.abot -. m.S.atop) in
                      Anchor { side = (if m.S.flip then `above else `below)
                             ; source = Rect { x = m.S.cx -. 0.5; y = m.S.atop
                                             ; width = 1.; height }
                             ; align = `center; offset = 0.; align_offset = 0. }
                  | None -> At (0., 0.))
                vs)
              ~data_attrs:[ ("data-keep-selection", "") ]
              ~on_dismiss:(fun _ -> close_cm st)
              [ box ~key:"cm-wrap" ~min_height:0
            [ keyed ~source:entries_sig
                ~key:(fun ((i, _) : int * S.cm_item) -> i)
                ~cmp:Stdlib.compare
                ~mount:(fun entry_sig -> cm_item_el st entry_sig) ]
            ; (* popover children must be standard kinds — the empty
                 branch's display:contents anchor has to sit inside a
                 box *)
              box ~key:"cm-sub-wrap"
                [ reactive
                    (fun sub ->
                      match sub with
                      | Some (idx, anchor, block_id, multi, sub) ->
                          cm_sub_el st idx anchor block_id multi sub
                      | None -> Logseq_el.nothing)
                    (Logseq_el.own context (cm_sub_state st)) ]
              ])))))
;;

(* -- delegated listeners --------------------------------------------- *)

let in_popups el = S.inside el;;

let cm_highlight st (el : Ui_services.el) =
  match (S.get st).S.cm with
  | Some { S.entries = [S.Ci_item (_, _, "edit-block")]; _ } ->
      (* The only item keeps keyboard focus when the pointer leaves the menu. *)
      ()
  | _ -> S.highlight_cm st
    (match
       el.Ui_services.closest
         ".ui__dropdown-menu-item, .ui__dropdown-menu-sub-trigger"
     with
     | Some it when
         it.Ui_services.closest
           "#block-context-menu, #block-context-submenu"
         <> None ->
         (match it.Ui_services.attr "data-cm-sub-item" with
          | Some idx -> Option.map (fun i -> S.Sub_item i) (int_of_string_opt idx)
          | None -> Option.bind (it.Ui_services.attr "data-cm-item")
              (fun idx -> Option.map (fun i -> S.Main_item i) (int_of_string_opt idx)))
     | _ -> None)

(* ---- page-ref hover preview ----
   cljs popup-preview-impl: mousemove on .preview-ref-link arms a 1000ms
   show timer; leaving the link/popup starts a 300/500ms hide timer *)

let pv_show_id : int option ref = ref None
let pv_hide_id : int option ref = ref None
let pv_pending : Ui_services.el option ref = ref None
let pv_generation = ref 0

let pv_cancel_show () =
  incr pv_generation;
  (match !pv_show_id with
   | Some id -> Ui_services.timers_clear_timeout id
   | None -> ());
  pv_show_id := None;
  pv_pending := None

let pv_cancel_hide () =
  match !pv_hide_id with
  | Some id ->
      Ui_services.timers_clear_timeout id;
      pv_hide_id := None
  | None -> ()

let preview_editing () =
  match Editor_state.editing () with
  | Some e -> S.preview_editor_scope e.Editor_state.scope
  | None -> false

let close_pv st =
  pv_cancel_show ();
  pv_cancel_hide ();
  (match Editor_state.editing () with
   | Some e when S.preview_editor_scope e.Editor_state.scope ->
       Editor_actions.exit_edit ~select:false
   | _ -> ());
  ignore (S.consume_preview_edit_exit ());
  S.close_pv st

let preview_row_extras ~render_references context counts : Tree.row_extras =
  let rows = List.fold_left (fun rows (uuid,count) ->
    if count <= 0 then rows else
    let expanded = Signal.state context.Lui_ui.ui_scheduler false in
    let right = Tree.reference_button ~uuid ~count ~expanded
      ~accessibility_identifier:("preview-reference-count-" ^ uuid) () in
    let below = Tree.reference_panel ~uuid ~expanded (render_references uuid) in
    Preview_rows.add uuid (right,below) rows) Preview_rows.empty counts in
  let find b = Option.bind b.Model.block_uuid (fun uuid -> Preview_rows.find_opt uuid rows) in
  { Tree.right_of_block = (fun b -> Option.map fst (find b))
  ; below_block = (fun b -> Option.map snd (find b))
  }

let pv_open st (wrap : Ui_services.el) =
  incr pv_generation;
  let generation = !pv_generation and graph = Router.repo () in
  pv_pending := Some wrap;
  let ref_value el =
    match el.Ui_services.attr "data-uuid" with
    | Some uuid when uuid <> "" -> Some uuid
    | _ -> el.Ui_services.attr "data-ref"
  in
  let is_current () =
    generation = !pv_generation
    && (S.get st).S.cm = None
    && graph = Router.repo ()
    && Option.exists (fun el -> el == wrap) !pv_pending
    && wrap.Ui_services.connected ()
  in
  match
    if wrap.Ui_services.connected () then
      match ref_value wrap with
      | Some _ as value -> value
      | None -> Option.bind (wrap.Ui_services.query "a[data-ref]") ref_value
    else None
  with
  | None -> ()
  | Some name ->
      ignore
        ((let* content = S.fetch_preview ~current:is_current graph name in
          match content with
          | None -> Js.Promise.resolve ()
          | Some content ->
            let* pv_rect = Subs_state.promise_of_task (Ui_services.dom_measure_element wrap) in
            if is_current () then S.set_pv st (Some { S.pv_rect; pv_content = content });
            Js.Promise.resolve ())
        |> Js.Promise.catch (fun error ->
          Ui_services.log_error ("preview loading failed",error);
          if generation = !pv_generation && graph = Router.repo () then
            S.set_pv st None;
          Js.Promise.resolve ()))

let preview_link (el : Ui_services.el) =
  Option.bind (el.closest ".preview-ref-link") (fun link ->
    let inside selector = Option.is_some (link.Ui_services.closest selector) in
    if inside ".property-block-container" then Some link
    else if List.exists inside
      [ ".property-value-container"; ".property-value-inner"; ".property-value-title"
      ; ".property-value" ] then None
    else Some link)

let pv_track st (el : Ui_services.el) =
  if el.Ui_services.closest ".ls-preview-popup" <> None
     || el.Ui_services.closest ".preview-task-history" <> None
     || preview_editing () then (
    pv_cancel_show ();
    pv_cancel_hide ())
  else
    match preview_link el with
    | Some wrap -> (
        pv_cancel_hide ();
        match !pv_pending with
        | Some p when Properties_state.same_el p wrap -> ()
        | _ ->
            pv_cancel_show ();
            pv_pending := Some wrap;
            pv_show_id :=
              Some
                (Ui_services.timers_timeout
                   (fun () -> pv_open st wrap) 1000))
    | None -> (
        pv_cancel_show ();
        match (S.get st).S.pv, !pv_hide_id with
        | Some _, None ->
            pv_hide_id :=
              Some
                (Ui_services.timers_timeout
                   (fun () -> close_pv st) 400)
        | _ -> ())

(* cljs popup-show! content = PopoverContent card classes +
   ls-preview-popup (page.css: pl-6); the tippy wrapper's remaining
   inline styles live in lui-overlay.css *)
let pv_popover (st : S.t) (p : S.pv) : t =
 Lui_elements.scoped (fun context ->
  Editor_state.ensure context;
  let content = p.S.pv_content in
  let block_preview = match content.S.pc_page with
    | Some page -> content.S.pc_root_uuid <> page.Model.page_uuid
    | None -> false in
  let library = match content.S.pc_page with
    | Some page -> page.Model.page_is_library
    | None -> false in
  let focused_root = if block_preview then content.S.pc_root_uuid else None in
  let blocks_s = Signal.state context.Lui_ui.ui_scheduler content.S.pc_blocks in
  let unregister =
    Editor_state.register_block_source ~scope:"preview" ~kind:Editor_state.Outliner
      ?focused_root ~page_is_library:library ~sync_committed_titles:true
      ~publish_blocks:(fun next -> Runtime.signal_set blocks_s next)
      (fun () -> Runtime.signal_get blocks_s)
  in
  Signal.on_dispose context.Lui_ui.ui_scope unregister;
  let extras = preview_row_extras context
    (Option.value content.S.pc_ref_counts ~default:[])
    ~render_references:(fun uuid ->
      Views_view.view ~kind:Views_state.KLinkedRefs ~owner:(Wire.Uuid uuid)) in
  (* same hover-reveal contract as the page title: actions only show
     while the pointer is over the title's content wrapper *)
  let hover = Signal.state context.Lui_ui.ui_scheduler false in
  let title_actions, properties =
    match content.S.pc_page with
    | Some page when not block_preview && Option.is_some content.S.pc_root_uuid ->
        [ Properties_area.title_actions ~hover page ],
        Properties_area.page_area ~scope:"preview" page
    | _ -> [], Logseq_el.nothing
  in
  let x, y, width, height = p.S.pv_rect in
  let target = Anchor { side = `below; source = Rect { x; y; width; height };
                        align = `center; offset = 0.; align_offset = 0. } in
  (Ui_components.with_props [ Ui_components.card_shadow; Ui_components.Prop.padding_left 24 ]
     (popover ~transition:Ui_components.popover_transition ~key:"pv-pop" ~target ~min_width:128
        ~padding:4
        ~border_color:"hsl(var(--border))" ~border_width:1
        ~corner_radius:6
        ~style_class:"ui__popover-content ls-preview-popup"
        ~on_dismiss:(fun _ ->
          match Editor_state.editing () with
          | Some e when S.preview_editor_scope e.Editor_state.scope ->
              S.suppress_preview_edit_exit e.Editor_state.uuid;
              Editor_actions.exit_edit ~select:false
          | _ ->
              if S.consume_preview_edit_exit () then () else close_pv st)
    [ Ui_components.with_props
        [Ui_components.Prop.padding_left 28; Ui_components.Prop.padding_bottom 64;
         Ui_components.Prop.font_weight 500]
      (scroll ~orientation:`vertical ~key:"pvw" ~style_class:"tippy-wrapper as-page" ~width:600
        ~min_width:200 ~padding:8
        ~margin_left:(-20) ~data_attrs:[ ("tabindex", "-1") ]
        [ column ~key:"pvp" ~style_class:"page"
            ~gap:32
            ~margin_bottom:64
            [ column ~key:"pvt" ~gap:0
                ~padding_vertical:(if block_preview then 0 else 2)
                ~margin_top:(if block_preview then 8 else if title_actions = [] then 0 else 16)
                ~margin_bottom:(if block_preview then 8 else 0)
                ~style_class:"ls-page-title content title"
                ~accessibility_identifier:"page title"
                [ box ~key:"pvtc"
                    ~style_class:"ls-page-title-container"
                    [ Ui_components.with_props [Ui_components.Prop.position `relative]
                      (row ~key:"pvtcw" ~cross:`center ~gap:8
                        ~style_class:"block-content-wrapper"
                        ~on_pointer_enter:(fun _ ->
                          Signal.set hover true;
                          Runtime.flush ())
                        ~on_pointer_leave:(fun _ ->
                          if Runtime.signal_get hover then (
                            Signal.set hover false;
                            Runtime.flush ()))
                        ([ Render.wrap ~cls:"block-title-wrap"
                             ~self:(Option.value (Option.bind content.S.pc_page
                               (fun page -> page.Model.page_uuid)) ~default:"")
                             content.S.pc_title ]
                         @ title_actions))
                    ]
                ; properties
                ]
            ; box ~key:"pvb" ~style_class:"ls-page-blocks"
                ~margin_top:16 ~margin_left:(-20) ~min_height:60
                ~data_attrs:[ ("style", "overflow:hidden") ]
                [ column ~key:"pvbi"
                    ~style_class:"page-blocks-inner"
                    ~data_attrs:[ ("data-cid", "preview") ]
                    [ keyed ~source:(Signal.value blocks_s) ~key:Tree.block_key ~cmp:String.compare
                        ~mount:(Tree.block_row_sig ~scope:"preview" ~library
                          ~setup:(fun _ source -> source, extras))
                    ; (* cljs page-preview-content mounts the real
                         page-cp, which carries add-button *)
                      Add_button.el ~scope:"preview"
                        ~previous_blank:(reactive
                          (Add_button.previous_blank ~scope:"preview")
                          (Signal.value blocks_s) (Editor_state.collapse_sig ()))
                        ~library
                        ?puuid:content.S.pc_root_uuid
                        ~flags:(fun ctx -> Logseq_el.own ctx
                          (Signal.map (fun blocks -> blocks <> [], false)
                            (Signal.value blocks_s))) ()
                    ]
                ]
            ]
        ])])))

let pv_dyn (st : S.t) : t =
  (* see ac_popover: signals must be built per mount *)
 Lui_elements.scoped (fun context ->
  (reactive
     ~equal:( == )
     (fun pv ->
       match pv with
       | None -> Logseq_el.nothing
       | Some p -> pv_popover st p)
     (Logseq_el.own context
        (Signal.map (fun (v : S.view) -> v.S.pv)
           (Signal.value (st.S.vs))))))

(* Block context menus own this navigation. Other menu systems keep
   their own keyboard handlers and must not be intercepted here. *)
let menu_key (st : S.t) ~down (ev : Ui_services.ev) =
  let modified_arrow =
    (ev.Ui_services.alt || ev.Ui_services.meta || ev.Ui_services.ctrl)
    && (match ev.Ui_services.key with
        | Some ("ArrowDown" | "ArrowUp" | "ArrowLeft" | "ArrowRight") -> true
        | _ -> false)
  in
  let editable_caret_key =
    match ev.Ui_services.key, ev.Ui_services.target with
    | Some ("ArrowLeft" | "ArrowRight" | "Home" | "End"), Some target ->
        target.Ui_services.editable ()
    | _ -> false
  in
  if modified_arrow || editable_caret_key
     || not (match ev.Ui_services.key with
        | Some ("ArrowDown" | "ArrowUp" | "ArrowLeft" | "ArrowRight"
               | "Home" | "End" | "Enter" | "Tab") -> down
        | Some " " ->
            (match (S.get st).S.cm with
             | Some { S.entries = [S.Ci_item (_, _, "edit-block")]; _ } ->
                 not (ev.Ui_services.alt || ev.Ui_services.meta
                      || ev.Ui_services.ctrl || ev.Ui_services.shift)
             | _ -> down)
        | _ -> false)
  then false
  else
  let menu =
    match (S.get st).S.cm, ev.Ui_services.target with
    | Some cm, Some target when not (Ui_services.env_component_menus ())
        && target.Ui_services.closest "#block-context-menu, #block-context-submenu" <> None ->
        let sub = cm.S.sub_open >= 0 in
        let entries =
          if not sub then cm.S.entries else
          match S.cm_sub_at st cm.S.sub_open with
          | Some (S.Sub_menu items) -> items
          | _ -> []
        in
        let surface_id =
          if sub then
            match S.cm_sub_at st cm.S.sub_open with
            | Some (S.Sub_menu _) -> "block-context-submenu"
            | _ -> "block-context-menu"
          else "block-context-menu"
        in
        Option.bind
          (Ui_services.dom_by_id surface_id)
          (fun menu -> let _,_,width,_ = menu.Ui_services.rect () in
            if width > 0. || menu.Ui_services.rect_pending ()
            then Some (cm, sub, entries) else None)
    | _ -> None
  in
  match menu with
  | None -> false
  | Some (cm, sub, entries) -> (
      let highlight idx = if sub then S.Sub_item idx else S.Main_item idx in
      let items =
        List.mapi (fun idx item -> idx, item) entries
        |> List.filter (function _, (S.Ci_item _ | S.Ci_sub _) -> true | _ -> false)
      in
      match (ev.Ui_services.key, items) with
      | Some "Enter", _ when ev.Ui_services.repeat -> true
      | Some "Tab", _ ->
          (* Base UI closes the menu for Tab and Shift+Tab. Shift+Tab
             from a submenu returns to its trigger; closing the root
             menu restores the focus captured before the menu opened. *)
          if ev.Ui_services.shift && sub then (
            cm_close_sub st;
            Option.iter (fun trigger -> trigger.Ui_services.focus ())
              (Ui_services.dom_by_id ("cm-sub-" ^ string_of_int cm.S.sub_open)))
          else dismiss_cm st cm;
          true
      | Some "ArrowRight", _ when not sub -> (
          let target_idx =
            match ev.Ui_services.target with
            | Some target -> (
                match target.Ui_services.closest "[data-cm-sub], [data-cm-item]" with
                | Some row -> (
                    match row.Ui_services.attr "data-cm-sub" with
                    | Some value -> int_of_string_opt value
                    | None ->
                        Option.bind (row.Ui_services.attr "data-cm-item")
                          int_of_string_opt)
                | None -> None)
            | None -> None
          in
          let current_idx =
            match target_idx with
            | Some _ as idx -> idx
            | None ->
                List.find_map
                  (fun (idx, _) ->
                    if cm.S.highlighted = Some (S.Main_item idx) then Some idx
                    else None)
                  items
          in
          match Option.bind current_idx (fun current ->
            List.find_opt (fun (idx, _) -> idx = current) items) with
          | Some (idx, (S.Ci_sub (_, subkind) as item)) ->
              Option.iter (!cm_press_open_ref st)
                (Ui_services.dom_by_id (cm_item_id ~sub:false idx item));
              (match (S.get st).S.cm, subkind with
               | Some opened, S.Sub_menu subitems when opened.S.sub_open = idx ->
                   S.arm_cm_sub_focus st;
                   List.find_mapi
                     (fun idx -> function
                       | (S.Ci_item _ | S.Ci_sub _) as item -> Some (idx, item)
                       | _ -> None)
                     subitems
                   |> Option.iter (fun (first, item) ->
                     focus_cm_item st ~sub:true first item)
               | _ -> ());
              true
          | _ -> true)
      | Some "ArrowLeft", _ when sub ->
          cm_close_sub st;
          Option.iter (fun trigger -> trigger.Ui_services.focus ())
            (Ui_services.dom_by_id ("cm-sub-" ^ string_of_int cm.S.sub_open));
          true
      | Some "ArrowLeft", _ -> true
      | Some (("ArrowDown" | "ArrowUp" | "Home" | "End") as k), _ :: _ ->
          let cur =
            match
              List.find_index
                (fun (idx, _) -> cm.S.highlighted = Some (highlight idx))
                items
            with
            | Some i -> i
            | None -> -1
          in
          let n = List.length items in
          let i =
            match k with
            | "ArrowDown" -> if cur < 0 then 0 else (cur + 1) mod n
            | "ArrowUp" -> if cur < 0 then n - 1 else (cur + n - 1) mod n
            | "Home" -> 0
            | _ -> n - 1
          in
          let idx, item = List.nth items i in
          focus_cm_item st ~sub idx item;
          true
      | Some " ", [_, S.Ci_item (_, _, "edit-block")] ->
          (* The native host may deliver the character after keydown.
             Keep focus in the menu until release so it cannot enter the block. *)
          if down then (
            if not ev.Ui_services.repeat then st.S.cm_space_epoch := Some cm.S.epoch)
          else if !(st.S.cm_space_epoch) = Some cm.S.epoch then
            run_cm_item st "edit-block";
          true
      | Some ("Enter" | " "), _ :: _ -> (
          match List.find_opt
              (fun (idx, _) -> cm.S.highlighted = Some (highlight idx))
              items with
          | Some (_, S.Ci_item (_, _, cmd)) -> run_cm_item st cmd; true
          | Some (idx, (S.Ci_sub _ as item)) ->
              Option.iter (!cm_press_open_ref st)
                (Ui_services.dom_by_id (cm_item_id ~sub idx item));
              true
          | Some _ -> assert false
          | None -> true)
      | _ -> false)
;;

let menu_keydown st ev = menu_key st ~down:true ev

(* Web popup surfaces own Escape through their layer registration only
   while the portaled color palette is open: the palette is a topmost
   layer the app state cannot see, so the document listener must let
   the registered layer unwind it first. Everywhere else the document
   listener handles Escape itself, so the root menu reaches dismiss_cm
   — restoring focus and preserving a multi-block selection — instead
   of the layer's plain close. The document listener runs in the
   capture phase, so it must not close an ancestor before the topmost
   layer receives the key. *)
let escape_in_web_layer (st : S.t) (ev : Ui_services.ev) =
  ev.Ui_services.key = Some "Escape"
  && (match ev.Ui_services.target with
      | Some el -> el.Ui_services.closest "[data-lui-layer-order]" <> None
      | None -> false)
  && (match (S.get st).S.cm with
      | Some cm when cm.S.sub_open >= 0 -> (
          match S.cm_sub_at st cm.S.sub_open with
          | Some (S.Sub_picker _) ->
              Ui_services.dom_query ".color-picker-presets" <> None
          | _ -> false)
      | _ -> false)

let handle_keydown (st : S.t) (ev : Ui_services.ev) =
  if ev.Ui_services.key <> Some " " || not ev.Ui_services.repeat then
    st.S.cm_space_epoch := None;
  (match ev.Ui_services.key with
   | Some ("ArrowDown" | "ArrowUp" | "ArrowLeft" | "ArrowRight"
          | "Home" | "End" | "Enter" | "Escape" | "Tab") ->
       cm_cancel_pending st
   | _ -> ());
  if ev.Ui_services.composing then ()
  else if S.ac_keydown st ev then (
    ev.Ui_services.prevent_default ();
    (* stopImmediate: same-target listeners registered later (the editor's
       own keydown) must not also react to the key the popup consumed *)
    ev.Ui_services.stop_immediate ())
  else if menu_keydown st ev then (
    ev.Ui_services.prevent_default ();
    ev.Ui_services.stop_immediate ())
  else if escape_in_web_layer st ev then ()
  else
    match ev.Ui_services.key, (S.get st).S.cm with
    | Some "Escape", Some cm ->
        if cm.S.sub_open >= 0 then (
          cm_close_sub st;
          Option.iter (fun trigger -> trigger.Ui_services.focus ())
            (Ui_services.dom_by_id ("cm-sub-" ^ string_of_int cm.S.sub_open)))
        else dismiss_cm st cm;
        ev.Ui_services.prevent_default ();
        ev.Ui_services.stop_immediate ()
    | Some "Escape", None when (S.get st).S.pv <> None ->
        (match Editor_state.editing () with
         | Some e when S.preview_editor_scope e.Editor_state.scope ->
             S.suppress_preview_edit_exit e.Editor_state.uuid
         | _ ->
             if S.consume_preview_edit_exit () then (
               ev.Ui_services.prevent_default ();
               ev.Ui_services.stop_immediate ())
             else (
               close_pv st;
               ev.Ui_services.prevent_default ();
               ev.Ui_services.stop_immediate ()))
    | _ -> ()
;;

let editor_offset_at_point block_id x y =
  match Editor_sink.conduit block_id, Editor_sink.container_rect block_id with
  | Some conduit, Some (left, top, _, _) ->
      conduit.Edit_input.offset_at
        ~x:(int_of_float (Float.round (x -. left)))
        ~y:(int_of_float (Float.round (y -. top)))
  | _ -> None

let preserve_text_selection block_id off =
  match Editor_actions.edit_model block_id with
  | Some m -> (
      match Edit_model.selection_range m with
      | Some (lo, hi) -> off >= lo && off <= hi
      | None -> false)
  | None -> false

let place_editor_caret_at_point block_id x y =
  let rec attempt retries =
    match editor_offset_at_point block_id x y with
    | Some off ->
        if not (preserve_text_selection block_id off) then
          Editor_actions.set_caret block_id off
    | None when retries > 0 ->
        (* Native hit measurement is asynchronous: the first call starts
           the host request and a near-future retry reads its reply. *)
        ignore
          (Ui_services.timers_timeout (fun () -> attempt (retries - 1)) 16)
    | None -> ()
  in
  attempt 4

let property_ref_target (el : Ui_services.el) =
  Option.bind (el.closest "[data-property-ref-uuid]") (fun chip ->
    match chip.attr "data-property-ref-uuid" with
    | Some uuid when Wire.is_uuid_string uuid ->
        Some (uuid, Option.value (chip.attr "data-property-ref-title") ~default:uuid)
    | _ -> None)

let handle_contextmenu st (ev : Ui_services.ev) =
  (* Keep a preview that owns the menu, but dismiss a hover card over
     the source link before opening that link's menu. *)
  (match ev.Ui_services.target with
   | Some el when (S.get st).S.pv <> None
                  && el.Ui_services.closest ".preview-ref-link" <> None
                  && el.Ui_services.closest ".ls-preview-popup" = None ->
       close_pv st
   | _ -> pv_cancel_show ());
  match ev.Ui_services.target with
  | None -> ()
  | Some el when el.Ui_services.closest ".property-k" <> None ->
      ev.Ui_services.prevent_default ()
  | Some el -> (
      match el.Ui_services.closest "[data-positioned-property]" with
      | Some anchor when not (Ui_services.env_publishing ()) ->
          ev.prevent_default ();
          ev.stop_propagation ();
          Properties_area.open_positioned_menu ~reference:(property_ref_target el) anchor
      | _ ->
      let scope = Editor_actions.scope_of_el el in
      let selected () =
        if Editor_state.selection_scope () = scope then
          Editor_actions.selected_uuids ()
        else []
      in
      let macro_occurrence () =
        match el.Ui_services.closest "[data-plugin-macro-slot]" with
        | Some slot -> slot.Ui_services.attr "data-plugin-macro-slot"
        | None -> None
      in
      let macro_occurrence_type () =
        match el.Ui_services.closest "[data-plugin-macro-slot]" with
        | Some slot -> slot.Ui_services.attr "data-plugin-macro-type"
        | None -> None
      in
      (* A right-click inside a rendered selection belongs to the text,
         including when the selected glyphs are part of a reference. *)
      match el.Ui_services.closest ".block-content[data-blockid]" with
      | Some content when Option.is_some (Ui_services.dom_text_selection ~at:(ev.x, ev.y) ()) ->
          if Ui_services.env_native_block_controls () then (
            ev.prevent_default ();
            ev.stop_propagation ();
            let ax, atop, abot = S.anchor_at_point ~x:ev.x ~y:ev.y in
            let block_id = Option.get (content.attr "data-blockid") in
            S.open_cm_read st ~scope ~ax ~atop ~abot ~block_id)
      | _ ->
      match Logseq_katex.source_of_element el with
      | Some (tex, _) ->
          ev.Ui_services.prevent_default ();
          ev.Ui_services.stop_propagation ();
          let ax, atop, abot = S.anchor_at_point ~x:ev.Ui_services.x ~y:ev.Ui_services.y in
          S.open_cm_edit ~math_tex:tex st ~scope ~ax ~atop ~abot ~block_id:""
      | None ->
      match property_ref_target el with
      | Some (ref_uuid, ref_title) ->
          ev.prevent_default ();
          ev.stop_propagation ();
          let ax, atop, abot = S.anchor_at_point ~x:ev.x ~y:ev.y in
          S.open_cm_property_ref st ~scope ~ax ~atop ~abot ~ref_uuid ~ref_title
      | None ->
      match el.Ui_services.closest ".block-tag[data-tag-uuid]" with
      | Some chip -> (
          (* cljs block-tag popup: its own menu, not the block/page menu *)
          match
            ( chip.Ui_services.attr "data-tag-uuid"
            , Option.bind
                (chip.Ui_services.attr "data-tag-id")
                int_of_string_opt
            , chip.Ui_services.attr "data-tag-priv"
            , el.Ui_services.closest
                ".bullet-container[data-blockid], .ls-block[data-blockid]" )
          with
          | Some tuuid, Some tid, priv, Some blk
            when tuuid <> "" -> (
              match blk.Ui_services.attr "data-blockid" with
              | Some bid ->
                  ev.Ui_services.prevent_default ();
                  ev.Ui_services.stop_propagation ();
                  let title =
                    match chip.Ui_services.attr "data-tag-title" with
                    | Some r -> r
                    | None -> tuuid
                  in
                  let ax, atop, abot =
                    S.anchor_at_point ~x:ev.Ui_services.x ~y:ev.Ui_services.y
                  in
                  S.open_cm_tag st ~scope ~ax ~atop ~abot ~block_id:bid
                    ~tag_uuid:tuuid ~tag_id:tid ~tag_title:title
                    ~priv:(priv = Some "true")
              | None -> ())
          | _ -> ())
      | None ->
      match Page_navigation.page_ref_target ev with
      | Some link -> (
          match Page_navigation.page_ref_destination link with
          | Some target ->
              ev.Ui_services.prevent_default ();
              ev.Ui_services.stop_propagation ();
              let block_id =
                match el.Ui_services.closest ".block-content[data-blockid]" with
                | Some content -> Option.value (content.Ui_services.attr "data-blockid") ~default:""
                | None -> ""
              in
              let ax, atop, abot =
                S.anchor_at_point ~x:ev.Ui_services.x ~y:ev.Ui_services.y
              in
              S.open_cm_link st ~scope ~ax ~atop ~abot ~block_id ~target
          | None -> ())
      | None ->
      (* Page and journal headers contain property outlines. Their bullets
         belong to the value block, even inside the page title wrapper. *)
      let block_target = el.Ui_services.closest
          ".bullet-container[data-blockid], .ls-block[data-originalblockid]" in
      match block_target, el.Ui_services.closest ".ls-page-title-context" with
      | None, Some title -> (
        let uuid = title.Ui_services.attr "data-page-uuid" in
        let model = Runtime.model () in
        match List.find_opt (fun (page : Model.page) -> page.page_uuid = uuid)
          (Option.to_list model.route_page @ model.journals) with
        | Some page ->
            ev.Ui_services.prevent_default ();
            ev.Ui_services.stop_propagation ();
            let ax, atop, abot =
              S.anchor_at_point ~x:ev.Ui_services.x ~y:ev.Ui_services.y
            in
            Runtime.send (Action.Page_menu_set
              (Some (ax, atop, abot, false, page.page_uuid)));
            Runtime.flush ()
        | None -> ())
      | Some blk, _ -> (
          let id =
            match blk.Ui_services.attr "data-originalblockid" with
            | Some oid -> Some oid
            | None -> blk.Ui_services.attr "data-blockid"
          in
          match id with
          | Some id ->
              ev.Ui_services.prevent_default ();
              ev.Ui_services.stop_propagation ();
              (* cljs tests the target's bullet class, not a bullet ancestor. *)
              let bullet_target =
                match el.Ui_services.closest ".bullet" with
                | Some bullet -> el.Ui_services.contains bullet
                | None -> false
              in
              if bullet_target || Editor_state.selection_scope () <> scope
                 || not (Editor_state.is_selected id) then
                Editor_actions.select_single_in ~scope id;
              (* cljs popup-show! receives the contextmenu event itself,
                 whose virtual anchor is the raw client point. *)
              let ax, atop, abot =
                S.anchor_at_point ~x:ev.Ui_services.x ~y:ev.Ui_services.y
              in
              S.open_cm st ~scope ~ax ~atop ~abot ~block_id:id
                ~occurrence_id:(macro_occurrence ()) ~occurrence_type:(macro_occurrence_type ())
                ~multi:(List.length (selected ()) >= 2)
          | None -> ())
      | None, None -> (
          (* Right-click inside a block selection shows the selection menu.
             A single selected block gets its own block menu. *)
          match el.Ui_services.closest ".ls-block[data-blockid]" with
          | Some blk -> (
              match
                (blk.Ui_services.attr "data-blockid"
                , selected ())
              with
              | Some id, _
                when el.Ui_services.closest ".block-editor" <> None
                     && (match Editor_actions.edit_model id with
                         | Some m -> Edit_model.has_selection m
                         | None -> false) -> (
                  (* right-click on selected text inside the editing
                     surface *)
                  if Ui_services.env_native_block_controls () then (
                    ev.Ui_services.prevent_default ();
                    ev.Ui_services.stop_propagation ();
                    place_editor_caret_at_point id ev.Ui_services.x ev.Ui_services.y;
                    let ax, atop, abot =
                      S.anchor_at_point ~x:ev.Ui_services.x
                        ~y:ev.Ui_services.y
                    in
                    S.open_cm_edit st ~scope ~ax ~atop ~abot ~block_id:id)
                  else
                    (* web: mirror the model selection into a live DOM
                       selection so the browser's own menu offers real
                       text items (Copy, Look Up…), then let it open *)
                    match Editor_actions.edit_model id with
                    | Some m -> (
                        match Edit_model.selection_range m with
                        | Some (lo, hi) ->
                            Editor_sink.select_range id lo hi
                        | None -> ())
                    | None -> ())
              | Some id, (first :: _ as sel)
                when List.exists (fun u -> u = id) sel ->
                  ev.Ui_services.prevent_default ();
                  ev.Ui_services.stop_propagation ();
                  let ax, atop, abot =
                    S.anchor_at_point ~x:ev.Ui_services.x ~y:ev.Ui_services.y
                  in
                  S.open_cm st ~scope ~ax ~atop ~abot ~block_id:first
                    ~occurrence_id:(macro_occurrence ()) ~occurrence_type:(macro_occurrence_type ())
                    ~multi:(List.length sel >= 2)
              | Some id, _
                when Ui_services.env_native_block_controls ()
                     && el.Ui_services.closest ".block-editor" <> None ->
                  (* the native host's right-click inside the editing
                     surface is a text-editing menu. Move a collapsed caret
                     to the clicked text offset first, while preserving an
                     existing selection when the click lands inside it. *)
                  ev.Ui_services.prevent_default ();
                  ev.Ui_services.stop_propagation ();
                  place_editor_caret_at_point id ev.Ui_services.x ev.Ui_services.y;
                  let ax, atop, abot =
                    S.anchor_at_point ~x:ev.Ui_services.x ~y:ev.Ui_services.y
                  in
                  S.open_cm_edit st ~scope ~ax ~atop ~abot ~block_id:id
              | Some id, _
                (* Table rows reuse .ls-block for selection identity, but
                   master exposes no block context menu there. *)
                when Ui_services.env_native_block_controls ()
                     && el.Ui_services.closest ".ls-table-row" = None
                     && not (el.Ui_services.editable ()) ->
                  ev.Ui_services.prevent_default ();
                  ev.Ui_services.stop_propagation ();
                  if Editor_state.selection_scope () <> scope
                     || not (Editor_state.is_selected id) then
                    Editor_actions.select_single_in ~scope id;
                  let ax, atop, abot =
                    S.anchor_at_point ~x:ev.Ui_services.x ~y:ev.Ui_services.y
                  in
                  S.open_cm st ~scope ~ax ~atop ~abot ~block_id:id ~multi:false
                    ~occurrence_id:(macro_occurrence ()) ~occurrence_type:(macro_occurrence_type ())
              | _ -> ())
          | None -> ()))
;;

let handle_click st (ev : Ui_services.ev) =
  (* Item activations belong to the typed control. Canceling their click
     would suppress checkbox changes and other browser default actions. *)
  match ev.Ui_services.target with
  | None -> ()
  | Some el ->
      if not (in_popups el) then (S.close_ac st; close_cm st; close_pv st)
;;

(* `ls:block-picker` {block, kind:"icon"|"emoji"} — the `p i`/`p r`
   selection chords open the same pickers anchored under the block row
   (the commands route through ls:editor-command, which only popups can
   service: icon_picker pulls in pages/comments that would cycle back
   into editor_keys) *)
let open_block_picker uuid emoji_only =
  match
    Ui_services.dom_query (".ls-block[data-blockid='" ^ uuid ^ "']")
  with
  | Some anchor ->
      let uuids, has_icon =
        block_picker_targets ~multi:(Editor_state.is_selected uuid) uuid
      in
      if emoji_only then
        ignore
          (Icon_picker.open_picker_with_opts ~anchor ~del:false
             ~opts:{ Icon_picker.emoji_only = true; sub = false }
             ~on_chosen:(fun c ->
               match c with
               | Icon_picker.Emoji id ->
                   List.iter
                     (fun u -> Comments_view.toggle_reaction u id)
                     uuids
               | _ -> ()))
      else
        Icon_picker.open_picker ~anchor ~del:has_icon ~on_chosen:(Page.set_icons uuids)
  | None -> ()

let handle_block_picker _st (ev : Ui_services.ev) =
  match ev.Ui_services.detail "block" with
  | Some uuid ->
      open_block_picker uuid (ev.Ui_services.detail "kind" = Some "emoji")
  | None -> ()

let cm_open_sub_at st (trg : Ui_services.el) (idx : int) =
  cm_cancel_pending st;
  match S.cm_sub_at st idx with
  | Some (S.Sub_menu _ | S.Sub_picker _) ->
      let tx, ty, tw, _th = trg.Ui_services.rect () in
      S.open_cm_sub st ~index:idx
        ~x:(tx +. tw +. Ui_components.nested_menu_side_offset ~parent_padding:4)
        ~y:(ty -. 4.)
  | None -> ()
;;

(* click-to-open path for the sub-trigger rows (cm_item_el installs it
   through cm_press_open_ref); re-reads the live cm state at press time *)
let _ =
  cm_press_open_ref :=
    fun st trg ->
      match trg.Ui_services.attr "data-cm-sub", (S.get st).S.cm with
      | Some s, Some _ -> (
          match int_of_string_opt s with
          | Some idx -> cm_open_sub_at st trg idx
          | None -> ())
      | _ -> ()
;;

let cm_point_in_triangle point_x point_y ax ay bx by cx cy =
  let cross x1 y1 x2 y2 =
    (x1 *. y2) -. (y1 *. x2)
  in
  let cross_a = cross (bx -. ax) (by -. ay) (point_x -. ax) (point_y -. ay) in
  let cross_b = cross (cx -. bx) (cy -. by) (point_x -. bx) (point_y -. by) in
  let cross_c = cross (ax -. cx) (ay -. cy) (point_x -. cx) (point_y -. cy) in
  let has_negative = cross_a < 0. || cross_b < 0. || cross_c < 0. in
  let has_positive = cross_a > 0. || cross_b > 0. || cross_c > 0. in
  not (has_negative && has_positive)

let cm_submenu_corridor_contains ~side ~child_bounds:(left, top, width, height)
    ~leave:(leave_x, leave_y) ~point:(point_x, point_y) =
  let right = left +. width in
  let bottom = top +. height in
  let buffer = 4. in
  match side with
  | "left" ->
      cm_point_in_triangle point_x point_y (leave_x +. buffer) leave_y right
        (top -. buffer) right (bottom +. buffer)
  | "above" ->
      cm_point_in_triangle point_x point_y leave_x (leave_y +. buffer)
        (left -. buffer) bottom (right +. buffer) bottom
  | "below" ->
      cm_point_in_triangle point_x point_y leave_x (leave_y -. buffer)
        (left -. buffer) top (right +. buffer) top
  | _ ->
      cm_point_in_triangle point_x point_y (leave_x -. buffer) leave_y left
        (top -. buffer) left (bottom +. buffer)

let cm_submenu_surface st idx =
  match S.cm_sub_at st idx with
  | Some (S.Sub_picker _) ->
      Ui_services.dom_query "[data-popup-owner='block-context-menu']"
  | Some (S.Sub_menu _) -> Ui_services.dom_by_id "block-context-submenu"
  | None -> None

let cm_submenu_corridor st idx leave point =
  match
    ( Ui_services.dom_by_id ("cm-sub-" ^ string_of_int idx)
    , cm_submenu_surface st idx )
  with
  | Some trigger, Some surface
    when not (trigger.Ui_services.rect_pending ())
         && not (surface.Ui_services.rect_pending ()) ->
      let tx, ty, tw, th = trigger.Ui_services.rect () in
      let sx, sy, sw, sh = surface.Ui_services.rect () in
      if sw <= 0. || sh <= 0. then false
      else
        let side =
          match surface.Ui_services.attr "data-side" with
          | Some side -> side
          | None ->
              if sx >= tx +. tw then "right"
              else if sx +. sw <= tx then "left"
              else if sy >= ty +. th then "below"
              else "above"
        in
        cm_submenu_corridor_contains ~side ~child_bounds:(sx, sy, sw, sh)
          ~leave ~point
  | _ -> false

let cm_hover_cancel_timer hover =
  Option.iter Ui_services.timers_clear_timeout !(hover.timer);
  hover.timer := None

let cm_hover_cancel hover =
  cm_hover_cancel_timer hover;
  hover.leave_point := None

let cm_hover_schedule st hover next =
  cm_hover_cancel_timer hover;
  hover.timer :=
    Some
      (Ui_services.timers_timeout
         (fun () ->
           hover.timer := None;
           match (S.get st).S.cm with
           | Some cm when cm.S.sub_open >= 0 ->
               (match next with
                | Some idx when idx <> cm.S.sub_open ->
                    Option.iter (fun trg -> cm_open_sub_at st trg idx)
                      (Ui_services.dom_by_id ("cm-sub-" ^ string_of_int idx))
                | Some _ -> ()
                | None -> cm_close_sub ~restore_trigger:false st)
           | Some _ ->
               (match next with
                | Some idx ->
                    Option.iter (fun trg -> cm_open_sub_at st trg idx)
                      (Ui_services.dom_by_id ("cm-sub-" ^ string_of_int idx))
                | None -> ())
           | None -> ())
         120)

let cm_point_in_el (x, y) (el : Ui_services.el) =
  let ex, ey, width, height = el.Ui_services.rect () in
  width > 0. && height > 0. && x >= ex && x <= ex +. width && y >= ey
  && y <= ey +. height

(* Web popup surfaces are portaled, so DOM ancestry does not represent
   layer ownership. Hover hit-testing is geometric; include the open
   palette rect before scheduling removal of its parent picker. *)
let cm_hovered_owned_surface st cm child_surface point =
  if child_surface <> None then true
  else if cm.S.sub_open < 0 then false
  else
    match S.cm_sub_at st cm.S.sub_open with
    | Some (S.Sub_picker _) -> (
        match Ui_services.dom_query ".color-picker-presets" with
        | Some presets -> (
            match presets.Ui_services.closest ".lui-popover" with
            | Some palette -> cm_point_in_el point palette
            | None -> false)
        | None -> false)
    | _ -> false

let cm_hover st hover (el : Ui_services.el) point =
  let child_surface =
    el.Ui_services.closest "#block-context-submenu, [data-popup-owner='block-context-menu']"
  in
  let candidate =
    Option.bind (el.Ui_services.closest "[data-cm-sub]") (fun trg ->
      Option.bind (trg.Ui_services.attr "data-cm-sub") (fun index ->
        Option.map (fun idx -> (trg, idx)) (int_of_string_opt index)))
  in
  match (S.get st).S.cm with
  | None -> cm_hover_cancel hover
  | Some cm when cm_hovered_owned_surface st cm child_surface point ->
      cm_hover_cancel_timer hover;
      hover.leave_point := None
  | Some cm when cm.S.sub_open < 0 ->
      (match candidate with
       | Some (trg, idx) -> cm_open_sub_at st trg idx
       | None -> ())
  | Some cm ->
      let in_corridor =
        Option.fold ~none:false
          ~some:(fun leave -> cm_submenu_corridor st cm.S.sub_open leave point)
          !(hover.leave_point)
      in
      (match candidate with
       | Some (_trg, idx) when idx = cm.S.sub_open ->
           cm_hover_cancel_timer hover;
           hover.leave_point := Some point
       | Some (_, _idx) when in_corridor -> cm_hover_cancel_timer hover
       | Some (_, idx) -> cm_hover_schedule st hover (Some idx)
       | None when in_corridor -> cm_hover_cancel_timer hover
       | None -> cm_hover_schedule st hover None)
;;

let handle_mousemove st hover (ev : Ui_services.ev) =
  match ev.Ui_services.target with
  | Some el -> (
      cm_hover st hover el (ev.Ui_services.x, ev.Ui_services.y);
      cm_highlight st el;
      (match el.Ui_services.closest ".menu-link-wrap" with
       | Some wrap -> (
           match wrap.Ui_services.query ".menu-link" with
           | Some lnk -> S.ac_mousemove st lnk
           | None -> ())
       | None -> ());
      if (S.get st).S.cm = None then pv_track st el)
  | None -> cm_hover_cancel hover
;;

(* preventDefault on popup mousedown so clicking a menu item never
   steals focus from the editor textarea (cljs behaves this way — the
   editor keeps focus while the autocomplete/page-ref popup is open) *)
let handle_mousedown _st (ev : Ui_services.ev) =
  match ev.Ui_services.target with
  | Some el when el.Ui_services.closest "#ui__ac" <> None
                 && el.Ui_services.closest "input, textarea, select, button" = None ->
      ev.Ui_services.prevent_default ()
  | _ -> ()

let install_listeners context st =
  let scope = context.Lui_ui.ui_scope in
  let hover = { timer = ref None; leave_point = ref None } in
  let cancel_hover () = cm_hover_cancel hover in
  cm_hover_cancellers :=
    (st, cancel_hover)
    :: List.filter (fun (owner, _) -> owner != st) !cm_hover_cancellers;
  Ui_services.dom_subscribe_document_event ~scope ~capture:true "keydown"
    (handle_keydown st);
  Ui_services.dom_subscribe_document_event ~scope ~capture:true "keyup"
    (fun ev ->
      if ev.Ui_services.key = Some " " && Option.is_some !(st.S.cm_space_epoch) then (
        if not ev.Ui_services.composing && menu_key st ~down:false ev then (
          ev.Ui_services.prevent_default ();
          ev.Ui_services.stop_immediate ());
        st.S.cm_space_epoch := None));
  Ui_services.dom_subscribe_document_event ~scope ~capture:true "contextmenu"
    (handle_contextmenu st);
  Ui_services.dom_subscribe_document_event ~scope ~capture:true "click"
    (handle_click st);
  Ui_services.dom_subscribe_document_event ~scope ~capture:true "mousedown"
    (handle_mousedown st);
  Ui_services.dom_subscribe_document_event ~scope "mousemove"
    (handle_mousemove st hover);
  Ui_services.dom_subscribe_document_event ~scope ~capture:true "ls:block-picker"
    (handle_block_picker st);
  (* the preview survives its trigger element (popup lives in the overlay
     layer); navigation must drop it like cljs' tippy instance dying with
     the reference node *)
  Ui_services.nav_subscribe_change ~scope (fun () ->
      S.close_ac st;
      close_cm st;
      close_pv st);
  Signal.on_dispose scope (fun () ->
      cancel_hover ();
      cm_hover_cancellers :=
        List.filter (fun (owner, _) -> owner != st) !cm_hover_cancellers;
      S.invalidate_ac st;
      pv_cancel_show ();
      pv_cancel_hide ();
      match !(S.active) with
      | Some current when current == st -> S.active := None
      | _ -> ());
  Tooltip.install ~scheduler:context.Lui_ui.ui_scheduler
;;

let render (_ms : Model.t Signal.signal) : t =
 Lui_elements.scoped (fun context ->
  let st = S.make context.Lui_ui.ui_scheduler in
  install_listeners context st;
  let ac_open =
    Logseq_el.own context
      (Signal.map (fun (v : S.view) ->
          match v.S.ac with
          | Some {anchor=None; _} | Some {previous_results=Some (_, []); _} -> false
          | ac -> S.ac_visible ac)
         (Signal.value (st.S.vs)))
  in
  let body =
    Logseq_el.fragment
      [ if_ ~test:ac_open (ac_popover st)
      ; pv_dyn st
      (* A block inside the preview can open this menu. Keep the menu
         above the preview in native popup paint and hit order. *)
      ; keyed ~source:(reactive (fun (v : S.view) ->
          match v.S.cm with
          | Some cm -> [cm.S.epoch]
          | _ -> []) (Signal.value st.S.vs))
          ~key:Fun.id ~cmp:Int.compare
          ~mount:(fun _ ->
            if Ui_services.env_component_menus () then cm_component_menu st
            else cm_popover st)
      ; Tooltip.el
      ; Editor_commands.popup_view ]
  in
  body)
