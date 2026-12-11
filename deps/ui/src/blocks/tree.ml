(* Block tree rendering — mirrors components/block.cljs outline structure:

   .ls-block [id=ls-block-<uuid> blockid containerid data-block-title
              data-block-format haschild data-collapsed level]
     .block-main-container
       .block-control-wrap
         a.block-control#control-<uuid> > span.control-show|control-hide
         a.bullet-link-wrap > span.bullet-container#dot-<uuid>[.bullet-closed]
           > span.bullet
       .block-content-or-editor-wrap
         .block-content-or-editor-inner
           .block-row
             .block-content-wrapper
               .block-content#block-content-<uuid>  |  .editor-wrapper .block-editor
     .block-children-container
       .block-children-left-border
       .block-children > .ls-block*

   Reactivity (view runs once): the editing/selected/collapsed sets live in
   Editor_state's signal; each row derives its class/attrs/branch from it via
   style_class_signal, attrs_signal_v, reactive and if_. *)

open Lui_elements

module S = Editor_state

type row_extras =
  { right_of_block : Model.block -> t option
  ; below_block : Model.block -> t option
  }

let with_editor_font elem : t =
 Lui_elements.scoped (fun ctx ->
  Settings_state.ensure ctx;
  (Ui_parts.string_prop Lui_protocol.FontFamily
     ~value:(reactive
       (fun _ ->
         let font = Settings_state.current_editor_font () in
         Settings_state.editor_font_family
           ~apple:(Lui_ui.host ctx = Lui_protocol.SwiftUIHost) font.ftype)
       (Settings_state.signal ())) elem))


let contains_sub = Str_util.contains

let block_key (b : Model.block) =
  match b.block_uuid with
  | Some u -> u
  | None -> "block-" ^ string_of_int (Option.value b.block_db_id ~default:0)

(* Rows first painted before their worker entity exists cannot query
   reactions safely. Remember that transition so the canonical repaint still
   performs the one acknowledgement load while preexisting rows with no
   reactions stay cheap. *)
let optimistic_reaction_rows : (string, unit) Hashtbl.t = Hashtbl.create 16

let track_mounted_row ~scope (b : Model.block) child =
  match b.block_uuid with
  | Some uuid ->
      Lazy_children.track_mounted ~scope ~uuid (Lui_elements.scoped (fun ctx ->
          Settings_state.ensure ctx;
          (Ui_parts.string_prop Lui_protocol.BackgroundValue
            ~value:(reactive (fun selection preferences ->
              if S.is_selected_in_view ~scope uuid selection then "var(--ls-block-highlight-color)"
              else if preferences.Settings_state.highlight_recent
                  && Settings_state.Recent_blocks.mem uuid preferences.recent_blocks
              then "var(--ls-secondary-background-color, var(--lx-gray-03))"
              else "transparent")
              (S.selection_sig ()) (Settings_state.signal ())) child)))
  | None -> child

(* -- per-row signals -- *)

(* Block drag visuals are driven by the shared session on both hosts. *)
let drag_target_zone ~scope uuid = function
  | Some { S.target = Some (target, zone); _ }
    when target.S.scope = scope && target.S.uuid = uuid -> Some zone
  | _ -> None

let row_class_str ~scope (b : Model.block) uuid selection
    (drag : S.drag_preview option) =
  let order_list = b.Model.block_order_list = Some "number" in
  let blank = String.trim b.block_title = "" in
  let embed = b.Model.block_original <> None in
  (* cljs :class order — dynamic flags first, base classes last *)
  (if S.is_selected_in_view ~scope uuid selection then "selected " else "")
  ^ (match drag with
     | Some { S.source; _ } when source.S.scope = scope && source.S.uuid = uuid ->
         "block-dragging "
     | _ -> match drag_target_zone ~scope uuid drag with
       | Some zone -> "block-drag-over block-drag-over-" ^ Block_drag.zone_name zone ^ " "
       | None -> "")
  ^ (if order_list then "is-order-list " else "")
  ^ (if blank then "is-blank " else "")
  ^ (if embed then "embed-block " else "")
  ^ (if Comments.is_comments_area b then "is-comments-area " else "")
  ^ "ls-block swipe-item"

(* effective collapse for a block: scoped UI overrides, then persisted
   set || view default — projected on the [collapse_view] carried by
   [collapse_sig] *)
let effective_collapsed_cv ~scope uuid default (v : S.collapse_view) =
  S.effective_collapsed_in_view ~scope uuid default v

let row_attrs_of ~scope ~depth ~editable uuid (b : Model.block)
    (v : S.collapse_view) =
  let can_fold = S.can_fold_block b in
  let embed = b.Model.block_original <> None in
  (* the row's DOM id is the kind's accessibility-identifier — it stays
     out of data_attrs so the id prop owns it *)
  [ ("data-blockid", uuid)
  ; ("data-editable", string_of_bool editable)
  ; ("data-containerid", uuid)
  ; ("data-block-title", b.block_title)
  ; ("data-comment-item", string_of_bool b.Model.block_is_comment)
  ; ("data-comments-area"
    , string_of_bool (Comments.is_comments_area b))
  ; ("data-block-format", "markdown")
  ; ("data-haschild", string_of_bool can_fold)
  ; ( "data-collapsed"
    , string_of_bool
        (can_fold
         && effective_collapsed_cv ~scope uuid b.block_default_collapsed v) )
  ; ("data-db-collapsable", string_of_bool b.Model.block_db_collapsable)
  ; (* cljs level = render depth (config :level, 0 at page root), not the
       db block/level *)
    ("data-level", string_of_int depth)
  ; ( "style"
    , "position:relative;padding:0.125rem 0;width:100%" )
  ]
  @ (if embed then [ ("data-originalblockid", fst (Option.get b.block_original)); ("data-embed", "true") ]
     else [])

let row_attrs_sig ~scope ~depth ~editable uuid (b : Model.block) =
  Signal.map
    (fun v -> row_attrs_of ~scope ~depth ~editable uuid b v)
    (S.collapse_sig ())

let collapsed_sig ~scope (b : Model.block) =
  let uuid = Option.value b.block_uuid ~default:"" in
  Signal.map
    (effective_collapsed_cv ~scope uuid b.block_default_collapsed)
    (S.collapse_sig ())

(* cljs data-has-heading on .block-main-container: block.css shifts the
   control wrap down so the bullet tracks the heading's first line *)
(* #..###### markdown prefix on the raw title is the heading too — the
   model only carries block_heading when the property normalized (e.g.
   fixtures that store the literal "# " prefix keep block_heading=None)
   so fall back to Render.heading_level like the title renderer does *)
let block_heading_lvl (b : Model.block) =
  match b.block_heading with
  | Some n when n >= 1 && n <= 6 -> Some n
  | _ -> (
      match Render.heading_level b.block_title with
      | Some (lvl, _) -> Some lvl
      | None -> None)

let block_heading_tag b = Option.map (fun level -> "h" ^ string_of_int level) (block_heading_lvl b)

let positioned_properties_line b =
  match block_heading_tag b with
  | Some tag -> Render.heading_first_line_height tag, Render.heading_top_margin tag
  | None -> 24, 0

(* Library keeps default page controls as bullets; explicit, inherited
   and PDF icons remain visible. Type precedence is shared with search. *)
let node_icon ~(library : bool) (b : Model.block) : Model.icon option =
  if b.block_original <> None then Some (Node_icon.tabler "arrow-narrow-right")
  else
  let cls name = List.mem ("logseq.class/" ^ name) b.block_tag_idents in
  let has_default = cls "Tag" || cls "Property" || cls "Page" || cls "Journal" in
  if b.block_icon <> None || b.block_tag_icons <> []
     || b.block_asset_type = Some "pdf" || (has_default && not library) then
    Node_icon.resolve ~own:b.block_icon ~is_class:(cls "Tag")
      ~is_property:(cls "Property") ~asset_type:b.block_asset_type
      ~inherited:b.block_tag_icons
      ~fallback:(if has_default then Some (Node_icon.tabler "file") else None)
  else None

let list_icon_width = 18

let order_marker (b : Model.block) =
  match b.block_order_marker, b.block_order_index with
  | Some marker, _ -> marker ^ "."
  | None, Some index -> string_of_int index ^ "."
  | None, None -> ""

let number_width b = max 22 (String.length (order_marker b) * 9 + 4)

let uses_wide_order_gutter ~library b =
  b.Model.block_order_list = Some "number"
  && (String.length (order_marker b) > 2 || node_icon ~library b <> None)

let bullet_size ~library (b : Model.block) =
  if b.block_order_list = Some "number" then
    number_width b + (if node_icon ~library b = None then 0 else list_icon_width)
  else if node_icon ~library b = None then 16
  else match block_heading_lvl b with
    | Some 1 -> 28 | Some 2 -> 24 | Some 3 -> 20
    | Some 4 -> 16 | Some 5 -> 13 | Some 6 -> 12
    | _ -> 16

let children_indent = 30
let collapse_control_width = 22

let guide_offset ~library b =
  let center =
    if b.Model.block_order_list = Some "number" then number_width b / 2 - 3
    else bullet_size ~library b / 2 in
  collapse_control_width + center - children_indent

let native_collapse_rail_props =
  [ Ui_components.Prop.cursor `pointer
  ; Ui_components.Prop.opacity 0.6
  ; Ui_components.Prop.hover_background
      "var(--lx-gray-10, var(--ls-primary-text-color))"
  ; Ui_components.Prop.hover_opacity 0.7
  ; Ui_components.Prop.pressed_opacity 1. ]

(* the active threading chain is view-independent state (the editing block
   and its ancestors) but computed from the main flat projection — the flat
   outliner publishes it per scheduler so nested rendering paths (sidebar,
   embeds, previews) observe the same chain without a projection of their
   own. Config comes from the plugin host's per-scheduler cells. *)
(* one stable state cell per scheduler: the flat outliner writes the chain
   it derives from its projection, nested paths read. Signal identity must
   not depend on which view happens to be mounted — an earlier design
   published the flat view's chain signal itself, and nested rows kept
   observing the stale cell after navigation remounted the publisher *)
let chain_cells : (Signal.scheduler * string list Signal.state) list ref = ref []

let threading_chain_state owner =
  match List.find_opt (fun (scheduler, _) -> scheduler == owner) !chain_cells with
  | Some (_, cell) -> cell
  | None ->
      let cell = Signal.state owner [] in
      chain_cells := (owner, cell) :: !chain_cells;
      cell

let threading_inputs owner =
  let config = Plugin_host.bullet_threading_value owner in
  (config, Signal.value (threading_chain_state owner))

let children_container ?on_toggle ~library uuid
    (bs : Model.block Signal.signal) content =
 Lui_elements.scoped (fun ctx ->
  let threading_config, threading_chain = threading_inputs ctx.Lui_ui.ui_scheduler in
  let guide_left b =
    let size = bullet_size ~library b in
    float_of_int (guide_offset ~library b)
    +. float_of_int size /. 2. -. float_of_int (size / 2) +. 0.5 in
  let rail =
    box ~key:("border-" ^ uuid) ~style_class:"block-children-left-border"
      ~width:4 ~corner_radius:2
      ~data_attrs:
        ([ "data-blockid", uuid ]
        @ if Option.is_some on_toggle then [ "data-collapse-owned", "true" ] else [])
      []
  in
  let rail =
    Option.fold ~none:rail
      ~some:(fun on_toggle ->
        Ui_parts.pressable ~on_press:(fun _ -> on_toggle ()) rail)
      on_toggle
  in
  (Ui_components.with_props
    [ Ui_components.Prop.position `relative; Ui_components.Prop.padding_top 2
    ; Ui_components.Prop.padding_left 1 ]
    (row ~key:("children-" ^ uuid) ~style_class:"block-children-container"
      ~margin_left:(children_indent - 1)
      ~margin_bottom:(-2)
      [ Ui_components.with_props
          ([ Ui_components.Prop.position `absolute
           ; Ui_components.Prop.inset_top 0.
           ; Ui_components.Prop.inset_bottom 0.
           ; Ui_components.Prop.z_index 1 ]
           @ if Ui_services.env_native_block_controls () then native_collapse_rail_props
             else [Ui_components.Prop.cursor `pointer])
          (Ui_parts.float_prop Lui_protocol.InsetLeft
            ~value:(reactive (fun b -> float_of_int (guide_offset ~library b - 1)) bs)
            rail)
      ; Ui_components.with_props
          [ Ui_components.Prop.position `absolute
          ; Ui_components.Prop.inset_top 0.
          ; Ui_components.Prop.inset_bottom 0. ]
          (Ui_parts.float_prop Lui_protocol.InsetLeft ~value:(reactive guide_left bs)
            (Ui_parts.int_prop Lui_protocol.WidthValue
              ~value:(reactive (fun (config : Plugin_protocol.bullet_threading_config) ->
                if config.threading_enabled then
                  max 1 (int_of_float (Float.round (Option.value config.threading_width ~default:1.)))
                else 1) threading_config)
              (Ui_parts.string_prop Lui_protocol.BackgroundValue
                ~value:(reactive (fun (config : Plugin_protocol.bullet_threading_config) chain ->
                  let active = config.threading_enabled && List.mem uuid chain in
                  if active then
                    Option.value config.threading_color
                      ~default:"var(--ls-link-text-color, var(--rx-blue-09))"
                  else "var(--lx-gray-04-alpha, var(--ls-guideline-color))")
                  threading_config threading_chain)
                (box ~key:("guide-" ^ uuid) ~style_class:"block-children-indent-guide"
                  ~width:1
                  ~background:"var(--lx-gray-04-alpha, var(--ls-guideline-color))" []))))
      ; content ])))

let heading_attrs (b : Model.block) =
  match block_heading_lvl b with
  | Some n -> [ ("data-has-heading", string_of_int n) ]
  | _ -> []

(* -- control wrap: collapse arrow + bullet -- *)

let icon_el uuid icon : t =
  let key = "ic-" ^ uuid in
  let glyph =
    if icon.Model.icon_kind = "emoji" && Ui_services.env_native_block_controls ()
    then Emoji_mart.emoji_char icon.icon_id else None in
  match glyph with
  | Some value ->
      (* The native text leaf places the glyph on the same 24px line as
         the block title. The emoji extension paints from its own origin. *)
      text ~key ~value ~width:16 ~height:24 ~font_size:"14px"
        ~margin_top:(-3) ~margin_bottom:3
        ~style_class:"ui__icon" ~line_height:"24px" ~text_alignment:`center []
  | None -> Icon_picker.icon_el ~key ~size:14. ~cls:"ui__icon" icon

(* cljs ldb/private-tags: built-in classes hidden/locked for direct use *)
let private_tag_ident (ident : string) : bool =
  List.mem ident
    [ "logseq.class/Page"; "logseq.class/Property"; "logseq.class/Tag";
      "logseq.class/Asset"; "logseq.class/Journal";
      "logseq.class/Whiteboard"; "logseq.class/Pdf-annotation" ]

(* cljs tags-cp hides internal classes plus built-ins marked
   :logseq.property.class/hide-from-node. *)
let hidden_tag_ident (ident : string) : bool =
  Outliner_ops.internal_tag_ident ident
  || List.mem ident
       [ "logseq.class/Comments"; "logseq.class/Comment"
       ; "logseq.class/Code-block"; "logseq.class/Quote-block"
       ; "logseq.class/Math-block"; "logseq.class/Pdf-annotation" ]

(* Editing focus changes affect at most two row occurrences (the old and new
   editor). A per-row map over the global editing target still dirties every
   mounted row just to recompute the same false value, so occurrences share
   row-local boolean states and one bridge republishes only the transition
   endpoints. *)
type editing_occurrence_entry =
  { occurrence_state : bool Signal.state
  ; mutable occurrence_users : int
  }

type editing_occurrence_registry =
  { occurrence_scheduler : Signal.scheduler
  ; occurrence_target : (string * string) option Signal.signal
  ; occurrence_entries : (string * string, editing_occurrence_entry) Hashtbl.t
  ; mutable occurrence_previous : (string * string) option
  ; occurrence_subscription : Signal.subscription option ref
  }

let editing_occurrence_registries : editing_occurrence_registry list ref = ref []

let editing_occurrence_registry scheduler target =
  match List.find_opt (fun registry ->
      registry.occurrence_scheduler == scheduler && registry.occurrence_target == target)
      !editing_occurrence_registries with
  | Some registry -> registry
  | None ->
      let registry =
        { occurrence_scheduler = scheduler
        ; occurrence_target = target
        ; occurrence_entries = Hashtbl.create 64
        ; occurrence_previous = Signal.get target
        ; occurrence_subscription = ref None
        }
      in
      let publish key value =
        match Hashtbl.find_opt registry.occurrence_entries key with
        | Some entry -> Signal.set entry.occurrence_state value
        | None -> ()
      in
      registry.occurrence_subscription :=
        Some
          (Signal.subscribe ~emit_initial:false target (fun next ->
            let previous = registry.occurrence_previous in
            if previous <> next then begin
              Option.iter (fun key -> publish key false) previous;
              Option.iter (fun key -> publish key true) next;
              registry.occurrence_previous <- next
            end));
      editing_occurrence_registries := registry :: !editing_occurrence_registries;
      registry

let editing_occurrence ctx ~scope uuid =
  let scheduler = ctx.Lui_ui.ui_scheduler in
  let target = S.editing_target_sig () in
  let registry = editing_occurrence_registry scheduler target in
  let key = (uuid, scope) in
  let entry =
    match Hashtbl.find_opt registry.occurrence_entries key with
    | Some entry ->
        entry.occurrence_users <- entry.occurrence_users + 1;
        entry
    | None ->
        let entry =
          { occurrence_state =
              Signal.state scheduler (registry.occurrence_previous = Some (uuid, scope))
          ; occurrence_users = 1
          }
        in
        Hashtbl.replace registry.occurrence_entries key entry;
        entry
  in
  Signal.on_dispose ctx.Lui_ui.ui_scope (fun () ->
    entry.occurrence_users <- entry.occurrence_users - 1;
    if entry.occurrence_users = 0 then begin
      Hashtbl.remove registry.occurrence_entries key;
      Signal.dispose_signal (Signal.value entry.occurrence_state);
      if Hashtbl.length registry.occurrence_entries = 0 then begin
        Option.iter Signal.dispose_subscription !(registry.occurrence_subscription);
        registry.occurrence_subscription := None;
        editing_occurrence_registries :=
          List.filter (fun current -> current != registry) !editing_occurrence_registries
      end
    end);
  Signal.value entry.occurrence_state

(* cljs block-control-icon-size: heading chrome sizes differ, collapsed
   bullets shrink *)
let control_wrap ?on_toggle ?siblings ?hover ?editing ?threading ?active_chain
    ?(wide_order_gutter = false) ?(flat = false) ?(depth = 0) ~scope ~collapse_scope ~library uuid
    (b : Model.block) : t =
 Lui_elements.scoped (fun ctx ->
  Settings_state.ensure ctx;
  (* flat rows pass threading inputs explicitly; nested rendering paths
     (sidebar, embeds, previews) fall back to the per-scheduler registry *)
  let threading, active_chain =
    match threading, active_chain with
    | Some _, Some _ -> threading, active_chain
    | _ ->
        let config, chain = threading_inputs ctx.Lui_ui.ui_scheduler in
        (Some config, Some chain)
  in
  let order_list = b.Model.block_order_list = Some "number" in
  let bullet_cls =
    "bullet-container cursor"
    ^ if order_list then " as-order-list typed-list" else ""
  in
  (* cljs block-control: an untitled block between its first and last
     sibling renders a bare .bullet-container until the row is hovered *)
  let empty_bullet =
    String.trim b.Model.block_title = ""
    &&
    match siblings with
    | Some siblings ->
        (match List.find_index (fun b -> b.Model.block_uuid = Some uuid) siblings with
         | Some i -> i > 0 && i < List.length siblings - 1
         | None -> false)
    | None -> S.has_siblings_on_both_sides ~scope uuid
  in
  let heading = block_heading_lvl b in
  let can_fold = S.can_fold_block b in
  let heading_attrs =
    ("data-has-children", string_of_bool can_fold)
    ::
    (match heading with
    | Some lvl -> [ ("data-heading", string_of_int lvl) ]
    | None -> [])
  in
  let editing = match editing with
    | Some signal -> signal
    | None -> editing_occurrence ctx ~scope uuid in
  (* one derived signal for all collapse-driven classes in this row —
     a fresh map per class_signal triples the subscriptions on every
     S.set publish. Owned into the row's scope so the collapse_sig
     subscription dies on unmount *)
  let cs = Logseq_el.own ctx (collapsed_sig ~scope:collapse_scope b) in
  let hover =
    lazy
      (match hover with
       | Some hover -> hover
       | None -> invalid_arg "Native block controls require row hover state")
  in
  (* the web reveals the fold caret only on row hover through the
     lui-core.css [data-has-children] rule; style-less backends use the
     row-wide hover signal for the same visibility contract *)
  let caret_shown c hovered =
    (c && (order_list || Ui_services.env_publishing ()))
    || (Ui_services.env_native_block_controls () && can_fold && hovered)
  in
  (* #dot-<uuid> + data-blockid/draggable on the bullet ride data_attrs
     and accessibility-identifier on the box (e2e target + imperative
     dnd contract); the classes go through Ui_parts.class_signal —
     --ls-block-icon-size lives in the lui-core.css [data-heading]
     rules *)

  let arrow =
    Ui_parts.class_signal cs
      (fun c ->
        "rotating-arrow"
        ^ if c then " collapsed" else " not-collapsed")
      (box ~key:("ra-" ^ uuid) ~foreground:"var(--ls-primary-text-color)"
         [ (* the web rotates .not-collapsed 90° — style-less
              backends have no element transform, so they swap
              in the pre-rotated svg *)
           reactive
             (fun c ->
               if c || not (Ui_services.env_native_block_controls ())
               then Ui_parts.rotating_arrow ("arw-" ^ uuid)
               else
                 icon ~key:("arw-" ^ uuid)
                   ~name:(`app "rotating-arrow-down")
                   ~point_size:16 ~margin_left:2 [])
             cs ])
  in
  let control_shell =
    if not (Ui_services.env_native_block_controls ()) then
      box ~key:("ctrlspan-" ^ uuid) ~opacity:1. [ arrow ]
    else
      box ~key:("ctrlspan-" ^ uuid)
        (* Mirror the visibility of control-hide on style-less backends.
           The outer control owns the visible and pressed opacity. *)
        ~opacity:(reactive (fun c hovered ->
          if c || caret_shown c hovered then 1.0 else 0.0)
          cs (Signal.value (Lazy.force hover)))
        [ arrow ]
  in
  let wide_order_gutter = flat || wide_order_gutter || uses_wide_order_gutter ~library b in
  let marker_width = if wide_order_gutter then max 36 (number_width b) else number_width b in
  let control_size =
    if order_list && wide_order_gutter then marker_width + list_icon_width
    else bullet_size ~library b in
  let bullet_height = if order_list then 24 else control_size in
  let accessible_preview_bullet =
    scope = "preview" && Ui_services.env_native_block_controls ()
    && Ui_services.env_is_mac () in
  let bullet_surface =
    let key = "dotw-" ^ uuid and accessibility_identifier = "dot-" ^ uuid in
    if accessible_preview_bullet then
      (* The existing document click handler opens the block from this
         bullet. A link exposes the same target to AppKit's AXPress. *)
      let title =
        Edit_runs.runs b.Model.block_title
        |> List.filter_map (fun (run : Edit_runs.run) ->
             match run.kind with
             | Plain -> Some run.text
             | Atomic when List.mem "ed-br" (String.split_on_char ' ' run.cls) ->
                 Some " "
             | Atomic when not (Wire.is_uuid_string run.display) -> Some run.display
             | Atomic | Delim -> None)
        |> String.concat "" |> String.trim
      in
      let label = if title = "" then I18n.t "block/open" else title in
      fun ?background_signal ?data_attrs_signal children ->
        link ~key ~accessibility_identifier ~label ~url:"#" ~target:`self_
          ~main:`center ~cross:`center ~corner_radius:8 ~width:control_size
          ~min_width:control_size ~height:bullet_height
          ?background_signal ?data_attrs_signal children
    else if order_list && not (Ui_services.env_native_block_controls ()) then
      (* Master renders the ordered-list bullet container as a span.  The
         browser stylesheet centers it inline; native keeps the typed row
         container because a text node is a leaf there. *)
      fun ?background_signal ?data_attrs_signal children ->
        text ~key ~accessibility_identifier ~corner_radius:8
          ~width:control_size ~min_width:control_size ~height:bullet_height
          ?background_signal ?data_attrs_signal children
    else
      fun ?background_signal ?data_attrs_signal children ->
        row ~key ~accessibility_identifier ~main:`center ~cross:`center
          ~corner_radius:8 ~width:control_size ~min_width:control_size
          ~height:bullet_height ?background_signal ?data_attrs_signal children
  in
  let collapse_control =
    let native = Ui_services.env_native_block_controls () in
    if native && not can_fold then
      (* Leaf rows can never expand. Keep the control column width without
         paying for a link, two visibility wrappers and an icon that are
         always invisible in the native outliner. *)
      spacer ~key:("ctrlleaf-" ^ uuid) ~width:collapse_control_width ~height:24 []
    else
      let key = "ctrl-" ^ uuid in
      let accessibility_identifier = "control-" ^ uuid in
      let children =
        [ Ui_parts.class_signal cs
            (fun c -> if caret_shown c true then "" else "control-hide")
            control_shell ]
      in
      let control =
        if native && (Option.is_some on_toggle || not (Ui_services.env_publishing ())) then
          let toggle () =
            match on_toggle with
            | Some toggle -> toggle ()
            | None when S.ready () ->
                Editor_actions.exit_edit ~select:false;
                Editor_actions.toggle_collapse ~scope:collapse_scope uuid
            | None -> ()
          in
          Ui_parts.string_prop Lui_protocol.AccessibilityLabel
            ~value:(I18n.t "block/children-label")
            (list_item ~key ~style_class:"block-control" ~background:"transparent"
               ~cross:`stretch
               ~min_width:collapse_control_width ~min_height:22 ~padding:2 ~margin_top:1
               ~accessibility_identifier ~data_attrs:[ "data-collapse-owned", "true" ]
               ~expanded:(reactive not cs)
               ~on_press:(fun _ -> toggle ())
               ~on_toggle:(fun expanded ->
                 if expanded = S.effective_collapsed ~scope:collapse_scope b then
                   toggle ())
               children)
        else
          link ~key ~style_class:"block-control"
            ~url:"#" ~target:`self_ ~min_width:collapse_control_width ~min_height:22
            ~padding:2 ~margin_top:1 ~accessibility_identifier
            ?on_press:(Option.map (fun toggle -> fun _ -> toggle ()) on_toggle)
            ~data_attrs:
              ([ "style", "text-decoration:none" ]
               @ if Option.is_some on_toggle then [ "data-collapse-owned", "true" ] else [])
            children
      in
      Ui_components.with_props
        [ Ui_components.Prop.font_size "0.875rem"
        ; Ui_components.Prop.line_height "1.42857"
        ; Ui_components.Prop.cursor `default
        ; Ui_components.Prop.user_select `none
        ; Ui_components.Prop.opacity 0.4
        ; Ui_components.Prop.pressed_opacity 0.3 ]
        control
  in
  let bullet_control =
    Ui_parts.class_signal cs
                (fun c -> bullet_cls ^ if c then " bullet-closed" else "")
                (Ui_components.with_props
                  (if order_list then [] else
                    [ Ui_components.Prop.hover_background Ui_components.block_bullet_ring ])
                (bullet_surface
                   ~background:(reactive (fun c ->
                     if c && not order_list then Ui_components.block_bullet_ring
                     else "transparent") cs)
                   ~data_attrs:
                     (reactive
                        (fun editing ->
                          [ ("data-blockid", uuid)
                          ; ("draggable", string_of_bool (not (Ui_services.env_publishing ())))
                          ; ("data-empty-bullet", string_of_bool (empty_bullet && not editing)) ]
                          (* This hover-only control keeps its existing Tab order
                             while remaining available to AppKit. *)
                          @ (if accessible_preview_bullet then [ ("tabindex", "-1") ] else []))
                        editing)
                   (if order_list then
                      [ label ~key:("ol-" ^ uuid) ~value:(order_marker b)
                          ~width:marker_width
                          ~line_height:"24px" ~white_space:`nowrap
                          ~foreground:"var(--lx-gray-11, var(--ls-secondary-text-color))" [] ]
                      @ (match node_icon ~library b with
                         | Some icon ->
                             [row ~width:list_icon_width ~main:`center ~cross:`center
                                [icon_el uuid icon]]
                         | None when wide_order_gutter -> [spacer ~width:list_icon_width []]
                         | None -> [])
                    else [ (match node_icon ~library b with
                      | Some icon -> icon_el uuid icon
                      | None
                        when b.Model.block_ls_type = Some "annotation"
                             || List.mem "logseq.class/Pdf-annotation"
                                  b.block_tag_idents ->
                          (* cljs annotation bullet is a colored pin, not a
                             filled dot *)
                          let color =
                            match b.Model.block_hl_color with
                            | Some "yellow" ->
                                "var(--ls-highlight-color-yellow, #fef2a4)"
                            | Some "red" ->
                                "var(--ls-highlight-color-red, #fdd8d8)"
                            | Some "pink" ->
                                "var(--ls-highlight-color-pink, #f9d8ec)"
                            | Some "green" ->
                                "var(--ls-highlight-color-green, #ccebd7)"
                            | Some "blue" ->
                                "var(--ls-highlight-color-blue, #cee7fe)"
                            | Some "purple" ->
                                "var(--ls-highlight-color-purple, #eddbf9)"
                            | Some "gray" ->
                                "var(--ls-highlight-color-gray, #e8e8e8)"
                            | Some c -> c
                            | None -> Ui_components.block_bullet_color
                          in
                          icon ~key:("pin-" ^ uuid) ~name:(`app "pin")
                            ~size:`sm ~foreground:color
                            ~data_attrs:[ ("data-blockid", uuid) ] []
                      | None ->
                          let bullet_el =
                            Ui_parts.string_prop Lui_protocol.StyleClass
                            ~value:(reactive (fun selection ->
                              if S.is_selected_in_view ~scope uuid selection then
                                "selected bullet"
                              else "bullet") (S.selection_sig ()))
                            (Ui_components.block_bullet ~key:("b-" ^ uuid)
                               ~opacity:(reactive (fun collapsed _ ->
                                 if not collapsed && Settings_state.document_mode () then 0. else 0.8)
                                 cs (Signal.value (Settings_state.state ())))
                               ~data_attrs:
                                 [ ("data-blockid", uuid) ]
                         ())
                          in
                          (* threading bullet highlight: on the active path the
                             bullet itself takes the thread color (the original
                             does this through :focus-within on the block) *)
                          (match threading, active_chain with
                           | Some threading, Some active_chain ->
                               let color_of config chain =
                                 let active = config.Plugin_protocol.threading_enabled && List.mem uuid chain in
                                 if active then
                                   Option.value config.Plugin_protocol.threading_color
                                     ~default:"var(--ls-link-text-color, var(--rx-blue-09))"
                                 else Ui_components.block_bullet_color
                               in
                               reactive
                                 (fun (config : Plugin_protocol.bullet_threading_config) ->
                                   if not config.Plugin_protocol.threading_enabled then bullet_el
                                   else
                                     Ui_parts.string_prop Lui_protocol.BorderColorValue
                                       ~value:(reactive (fun chain ->
                                         (* the original ring follows the bullet color: gray when idle,
                                            thread color on the active path *)
                                         if List.mem uuid chain then
                                           color_of config chain
                                         else Ui_components.block_bullet_ring)
                                         active_chain)
                                       (Ui_parts.string_prop Lui_protocol.BackgroundValue
                                           ~value:(reactive (fun chain ->
                                             (* the original paints the whole bullet in the
                                                thread color on the active path *)
                                             color_of config chain)
                                             active_chain)
                                           bullet_el))
                                 threading
                           | _ -> bullet_el))
                ])))
  in
  (* Native ignores the browser's relative top offset. Paired margins
     shift the heading controls and their hit targets within the same row space. *)
  let native_heading_offset =
    if Ui_services.env_native_block_controls () then
      match heading with
      | Some 1 -> Some 16
      | Some 2 -> Some 10
      | _ -> None
    else None
  in
  (* threading elbow: the original plugin's curved connector
     (border-left + border-bottom + bottom-left-radius on the control
     row's ::before) linking the parent's vertical thread into this
     block's bullet. Nested rows only — root rows have no parent thread.
     The vertical segment starts at the row top, where the children
     container's continuous guide already passes ~1px left of the row
     edge, and the curve turns right at bullet mid-height. *)
  let threading_elbow =
    match threading, active_chain with
    | Some threading, Some active_chain
      when (not flat) && depth > 0 && not b.Model.block_is_page ->
        reactive
          (fun (config : Plugin_protocol.bullet_threading_config) ->
            if not config.Plugin_protocol.threading_enabled then Logseq_el.nothing
            else
              reactive
                (fun chain ->
                  let width =
                    Float.max 1. (Option.value config.Plugin_protocol.threading_width ~default:1.) in
                  let color =
                    if List.mem uuid chain then
                      Option.value config.Plugin_protocol.threading_color
                        ~default:"var(--ls-link-text-color, var(--rx-blue-09))"
                    else "var(--lx-gray-04-alpha, var(--ls-guideline-color))" in
                  Ui_components.with_props
                    [ Ui_components.Prop.position `absolute
                    ; Ui_components.Prop.inset_left (-1.)
                    ; Ui_components.Prop.inset_top 0.
                    ; Ui_components.Prop.pointer_enabled false ]
                    (Lui_elements.paint ~key:("elbow-" ^ uuid) ~width:28 ~height:14
                       ~ops:[ Lui_elements.stroke_path
                                ~commands:[ Move_to (1., 0.); Line_to (1., 2.)
                                          ; Cubic_to (1., 7.52, 6.52, 12., 11., 12.)
                                          ; Line_to (26., 12.) ]
                                ~color ~width ~cap:`round ~join:`round ]
                       []))
                active_chain)
          threading
    | _ -> Logseq_el.nothing
  in
  Ui_components.with_props [ Ui_components.Prop.position `relative ]
  (row ~key:("ctrlw-" ^ uuid) ~height:24 ~cross:`center
    ?margin_top:native_heading_offset ?margin_bottom:(Option.map Int.neg native_heading_offset)
    ~style_class:"block-control-wrap"
    ~data_attrs:
      (heading_attrs
      @ [ ( "style"
          , "position:relative"
            ^
            match heading with
            | Some 1 -> ";top:1rem"
            | Some 2 -> ";top:0.625rem"
            | _ -> "" )
        ])
    [ threading_elbow
    ; (if b.Model.block_is_page then Logseq_el.nothing
       else
         reactive
           (function
             | None -> Logseq_el.nothing
             | Some (user : Model.rtc_user) ->
                 avatar ~key:("editing-" ^ user.ru_uuid) ~width:16 ~height:16
                   ~background:(Collaborators.uuid_color user.ru_uuid)
                   ~text:(Collaborators.initials user.ru_name)
                   ~label:user.ru_name
                   ~data_attrs:[ "data-tooltip", user.ru_name ] [])
           (Rtc_flows.editor_for_block ctx uuid))
    ; collapse_control
    ; (if Ui_services.env_native_block_controls () && not order_list then
         bullet_control
       else
         row ~key:("blw-" ^ uuid) ~style_class:"bullet-link-wrap" ~cross:`center
           ~margin_left:(if order_list then -3 else 0)
           ~foreground:"var(--ls-primary-text-color)"
           ~data_attrs:
             [ ( "style"
               , "display:inline-flex;align-items:center;line-height:1;\
                  vertical-align:middle" )
             ]
           [ bullet_control ])
    ]))

(* -- content vs editor -- *)

(* cljs .with-bg-color: the built-in closed values resolve to their
   color title ("yellow" …), custom colors to a hex string — either way
   the value doubles as a CSS color. *)
let block_bg_css = function
  | "yellow" -> "var(--ls-highlight-color-yellow, #fef2a4)"
  | "red" -> "var(--ls-highlight-color-red, #fdd8d8)"
  | "pink" -> "var(--ls-highlight-color-pink, #f9d8ec)"
  | "green" -> "var(--ls-highlight-color-green, #ccebd7)"
  | "blue" -> "var(--ls-highlight-color-blue, #cee7fe)"
  | "purple" -> "var(--ls-highlight-color-purple, #eddbf9)"
  | "gray" -> "var(--ls-highlight-color-gray, #e8e8e8)"
  | c -> c

let query_owner (b : Model.block) =
  if Render.is_query_block b || Render.is_cards_block b then b.block_uuid else None

let content_el ?page_title ?query_function ?highlight ~scope ~editable uuid (b : Model.block) : t =
  (* style width:100% — cljs parity (block.cljs): gives the inline element a
     nonzero box so empty blocks stay clickable. cursor:text in the style
     string is ignored by the native host; the cursor prop is what it
     reads, and an I-beam is the pointer for rendered block text. *)
  Ui_components.with_props [ Ui_components.Prop.cursor `text ]
  (column ~key:("content-" ^ uuid) ~style_class:"block-content"
    ~min_height:24 ~min_width:0 ~main:`center ~cross:`stretch ~grow:1.
    ~accessibility_identifier:("block-content-" ^ uuid)
    ~data_attrs:
      ([ ("data-blockid", uuid); ("data-containerid", uuid)
       ; ( "style"
         , "width:100%;white-space:pre-wrap;word-wrap:break-word;\
            cursor:text;max-width:100%" )
       ; ( "data-type"
         , Option.value b.Model.block_ls_type ~default:"default" ) ]
       @ (if editable then [ ("data-edit-scope", scope) ] else [])
       @
       match b.Model.block_hl_color with
       | Some c -> [ ("data-hl-color", c) ]
       | None -> [])
    (match b.Model.block_asset_type with
     | Some ext when not (Asset_dom.is_media ext) ->
         [ Asset_dom.content_view uuid b ]
     | _ ->
     let resolved_title = S.title_for uuid b.block_title in
     let native_plain_title =
       if Ui_services.env_paints_caret ()
          && not b.Model.block_is_query
          && not (Render.is_cards_block b)
          && Render.title_outer_kind b = Some `inline
          && b.Model.block_ls_type <> Some "annotation"
          && Option.is_none highlight
       then
         match Render_inline.plain_text ~allow_newlines:true resolved_title with
         | Some _ ->
             Some
               (Render.title_block ~self:uuid ~annot:true ?query_function ~editable
                  ~resolved:resolved_title b)
         | None -> None
       else None
     in
     match native_plain_title with
     | Some title -> title
     | None ->
         [ row ~key:("bci-" ^ uuid)
             ~main:`space_between
             [ Ui_components.with_props
                 [ Ui_components.Prop.flex_wrap `wrap ]
                 (row ~key:("bh-" ^ uuid) ~style_class:"block-head-wrap"
                    ~main:`space_between ~cross:`center ~grow:1.
                    ~data_attrs:[ ("style", "width:100%") ]
                    (if b.Model.block_is_query && not (Ui_services.env_publishing ()) then
                       Query_builder.block_el uuid b
                       :: (if Render.is_cards_block b then [ Render.practice_el ~eid:b.Model.block_db_id ] else [])
                     else
                       match Render.title_outer_kind b with
                       | Some `block ->
                           [ column ~key:("bt-" ^ uuid) ~grow:1. ~min_width:0 ~cross:`stretch
                               (Render.title_block ~self:uuid ~annot:true ?query_function ?highlight
                                  ~editable
                                  ~resolved:resolved_title b) ]
                       | Some `flex ->
                           [ row ~key:("bt-" ^ uuid) ~grow:1.
                               (Render.title_block ~self:uuid ~annot:true ?query_function ?highlight
                                  ~editable
                                  ~resolved:resolved_title
                                  b)
                           ]
                       | Some `inline_flex ->
                           [ Views_view.query_title_on_page ~page_title ~block_uuid:uuid
                               ~title:
                                 (if String.trim b.Model.block_title = "" then None
                                  else
                                    Some
                                      (row ~key:("bt-" ^ uuid)
                                         (Render.title_block ~self:uuid ~annot:true ?query_function
                                            ?highlight ~editable
                                            ~resolved:resolved_title
                                            b)))
                           ]
                       | Some `inline ->
                           [ row ~key:("bt-" ^ uuid)
                               ?cross:(if Render.is_cards_block b then Some `center else None)
                               ~grow:(if block_heading_lvl b <> None then 1. else 0.)
                               (Render.title_block ~self:uuid ~annot:true ?query_function ?highlight
                                  ~editable
                                  ~resolved:resolved_title
                                  b)
                           ]
                       | None ->
                           Render.title_block ~self:uuid ~annot:true ?query_function ?highlight
                             ~editable ~resolved:resolved_title
                             b))       ]
         ]))

let editor_el ?(cls = "") ?typography uuid scope : t =
  Editor_surface.mount ~cls ?typography uuid scope

let content_wrapper ?page_title ?query_function ?highlight ~scope ~editable uuid (b : Model.block) : t =
  (* cljs puts .block-content-wrapper only around display content;
     the editor replaces it directly under .block-row. Native hit testing
     reads data-blockid/data-edit-scope from block-content itself, so the
     web-only wrapper row is not needed there. *)
  let target =
    Jump_state.target ~enabled:editable ~key:"content"
      ~owner:(Jump_state.owner ~scope ~container:uuid)
      ~activate:(fun () -> Editor_actions.enter_edit ~scope uuid (-1))
      (content_el ?page_title ?query_function ?highlight ~scope ~editable uuid b)
  in
  if Ui_services.env_paints_caret () then target
  else
    row ~key:("cw-" ^ uuid)
      ~style_class:"block-content-wrapper" ~grow:1.
      ~data_attrs:[ ("style", "user-select:text;overflow-x:visible") ]
      [ target ]

let asset_transfer uuid =
  Lui_elements.scoped (fun ctx ->
    let repo = Runtime.repo () in
    let current_progress =
      Logseq_el.own ctx
        (Signal.map (fun _ -> Asset_progress.find repo uuid)
           (Asset_progress.signal ~scheduler:ctx.ui_scheduler))
    in
    reactive
      (function
        | None -> Logseq_el.nothing
        | Some p ->
            let direction =
              I18n.t (if p.Asset_progress.ap_direction = "upload"
                      then "asset/uploading" else "asset/downloading")
            in
            let fraction = Asset_progress.fraction p in
            let description =
              match fraction with
              | Some value -> Printf.sprintf "%s %d%%" direction (int_of_float (value *. 100.))
              | None -> direction
            in
            column ~key:"asset-transfer" ~gap:4
              [ text ~font_size:"0.875rem" ~value:description []
              ; (match fraction with
                 | Some value -> progress ~width:120 ~height:4 ~value
                                   ~background:"var(--ls-quaternary-background-color)" []
                 | None -> spinner ~size:`sm []) ])
      current_progress)

let content_or_editor ?page_title ?query_function ?highlight ~editable ~editing uuid scope (b : Model.block) : t =
  (* cljs unmounts .block-content while editing and removes the editor
     entirely in normal mode — .block-title-wrap must be absent for the
     edited block or e2e counts a stale title *)

  reactive
    (fun editing ->
      match b.Model.block_asset_type with
      | Some ext when Asset_dom.is_media ext || Asset_dom.whiteboard_plugin ext <> None ->
          (* media asset blocks keep the embed visible while the block is being
             edited (cljs renders content + editor inside the same wrap).
             whiteboards share the path: the host-owned surface (live plugin
             iframe) replaces text content entirely, so the click-to-edit
             jump target must not wrap it *)
          column ~key:("ae-" ^ uuid) ~grow:1.
            [ Asset_dom.block_view uuid b
            ; asset_transfer uuid
            ; if editing && editable then editor_el uuid scope else Logseq_el.nothing ]
      | _ -> (
          match b.Model.block_display_type with
          | Some "code" ->
              (* Esc from CodeMirror sets raw-mode (cljs :editor/raw-mode-block)
                 and re-enters the plain editor; otherwise CM stays mounted *)
              if editing && editable && Editor_state.is_raw_code uuid then
                editor_el uuid scope
              else
                content_wrapper ?page_title ?query_function ?highlight ~scope ~editable uuid b
          | _ ->
              if editing && editable then
                (match block_heading_tag b with
                 | Some tag ->
                     editor_el ~cls:(" uniline-block " ^ tag)
                       ~typography:(Render.heading_typography_props tag) uuid scope
                 | None ->
                     let editor = editor_el uuid scope in
                     if b.block_display_type <> Some "quote" && Render.quote_body b.block_title <> None
                     then Render.quote_surface ~key:("quote-editor-" ^ uuid) [editor]
                     else editor)
              else content_wrapper ?page_title ?query_function ?highlight ~scope ~editable uuid b))
    editing

(* -- tags chips (components/block.cljs tags-cp): sibling of the content
   wrapper so they stay visible while the block is being edited. Tags that
   still appear inline in the title ("#tag") are skipped — they render in
   the title itself. -- *)

(* cljs block-tag: at rest the chip reads '#tag'; hovering anywhere on
   .block-tag swaps the leading # for an x that removes the tag value
   off the owner entity (block or page). Private tags never show the
   x. The web's ancestor-hover has no prop channel — pointer
   enter/leave on every chip node feeds a hover signal that drives
   both opacities, and the x only presses while revealed (at rest it
   invisibly overlays the #). *)
let tag_chip ~key ~owner_uuid ~tag ~tuuid ~ident ~dbid : t =
  let priv = private_tag_ident ident in
  Lui_elements.scoped (fun context ->
    let hov = Signal.state context.Lui_ui.ui_scheduler false in
    let enter _ =
      Signal.set hov true;
      Runtime.flush ()
    in
    let leave _ =
      if Runtime.signal_get hov then (
        Signal.set hov false;
        Runtime.flush ())
    in
    (* only the chip root owns hover tracking: enter/leave handlers on
       descendants reset the state while the pointer moves between the
       hash, x, and label inside the same chip. *)
    (Ui_components.with_props
       [ Ui_components.Prop.position `relative
       ; Ui_components.Prop.corner_radius 4
       ; Ui_components.Prop.padding_left (if priv then 4 else 8)
       ; Ui_components.Prop.padding_right 4
       ; ( Ui_components.Prop.hover_background "var(--lx-gray-03)" ) ]
       (row ~key:("tag-" ^ key) ~cross:`center ~shrink:0.
          ~style_class:"block-tag"
          ~on_pointer_enter:enter ~on_pointer_leave:leave
          ~data_attrs:
            [ ("data-tag-uuid", tuuid)
            ; ("data-tag-id", string_of_int dbid)
            ; ("data-tag-title", tag)
            ; ("data-tag-priv", if priv then "true" else "false")
            ; ( "style"
              , "display:inline-flex" )
            ]
    [ row ~key:("tc-" ^ key) ~cross:`center ~shrink:0.
        [ (* the # and the remove-x stack — the x overlays the # and
             contributes no flow width *)
          stack ~key:("hx-" ^ key)
            [ Ui_parts.float_prop Lui_protocol.Opacity
                ~value:(reactive (fun h -> if h then 0. else 0.7) (Signal.value hov))
                (Ui_components.with_props
                   [ Ui_components.Prop.font_size "0.875rem"
                   ; Ui_components.Prop.font_weight 400
                   ; Ui_components.Prop.user_select `none ]
                   (text ~key:("th-" ^ key)
                      ~style_class:"hash-symbol"
                      ~foreground:
                        "var(--lx-accent-11, var(--ls-tag-text-color))"
                      ~value:"#" []))
            ; (if priv || Ui_services.env_publishing () then Logseq_el.nothing
               else
                 (* icon admits no Press events; the small box carries the
                    press while the icon itself stays purely visual. *)
                 Ui_parts.pressable
                   ~on_press:(fun _ ->
                     if Runtime.signal_get hov then
                       ignore
                         (Outliner_ops.apply_and_refresh
                            [ Outliner_ops.op "delete-property-value"
                                [ Wire.Uuid owner_uuid
                                ; Wire.Keyword "block/tags"
                                ; Wire.Int dbid ] ]))
                   (Ui_parts.float_prop Lui_protocol.Opacity
                      ~value:(reactive (fun h -> if h then 0.7 else 0.) (Signal.value hov))
                      (Ui_components.with_props
                         [ Ui_components.Prop.user_select `none
                         ; Ui_components.Prop.cursor `pointer ]
                         (row ~key:("tx-" ^ key) ~cross:`center
                            ~style_class:"tag-x"
                            ~margin_top:1 ~margin_right:2
                            ~data_attrs:
                              [ ( "aria-label"
                                , I18n.t "block/remove-this-tag" ) ]
                            [ spacer ~key:("txs-" ^ key) ~width:2 []
                            ; icon ~key:("txi-" ^ key)
                                ~name:(`app "x")
                                ~point_size:13
                                ~foreground:"hsl(var(--muted-foreground))"
                                [] ])))) ]
        ; (* delegated click/context-menu paths read data-uuid/data-ref
             off the anchor; a.tag css keeps matching the link's <a> *)
          Ui_components.tag_link_appearance (Ui_components.with_props
            [ Ui_components.Prop.font_size "0.875rem"
            ; Ui_components.Prop.font_weight 400
            ; Ui_components.Prop.position `relative ]
            (link ~key:("ta-" ^ key)
               ~url:"#" ~target:`self_
               ~style_class:"tag"
            ~data_attrs:
              [ ("tabindex", "0"); ("draggable", string_of_bool (not (Ui_services.env_publishing ())))
              ; ("data-uuid", tuuid)
              ; ("data-ref", String.lowercase_ascii tag) ]
            (* a.tag is an inline text run on the web — it never wraps
               mid-word inside the chip; the child text gets the tag
               color itself — the anchor's accent doesn't cascade *)
            [ text ~key:"ts" ~value:tag ~white_space:`nowrap ~max_width:160
                ~text_overflow:`ellipsis ~overflow:`hidden
                ~foreground:Ui_components.tag_link_foreground [] ]))
        ] ])))

let tags_el uuid (b : Model.block) : t =
  let quads =
    try List.map2
          (fun (tag, (tuuid, ident)) dbid -> (tag, tuuid, ident, dbid))
          (List.combine b.block_tags
             (List.combine b.block_tag_uuids b.block_tag_idents))
          b.block_tag_db_ids
    with Invalid_argument _ ->
        List.map (fun t -> (t, "", "", 0)) b.block_tags
  in
  let visible =
    List.filter_map
      (fun (tag, tuuid, ident, dbid) ->
        (* cljs inline-tag? drops a tag only when the raw title carries it
           as a #[[uuid]] ref (titles are normalized to uuid form). LUI
           titles keep the written form, so #name and #[[name]] count as
           inline too — but [#A] priority syntax is NOT inline: cljs
           renders it as literal text and keeps the tag chip *)
        let inline =
          (tuuid <> "" && I18n.contains b.block_title ("#[[" ^ tuuid ^ "]]"))
          || I18n.contains b.block_title ("#[[" ^ tag ^ "]]")
          || (I18n.contains b.block_title ("#" ^ tag)
              && not (I18n.contains b.block_title ("[#" ^ tag ^ "]")))
        in
        if inline || hidden_tag_ident ident then None
        else Some (tag, tuuid, ident, dbid))
      quads
  in
  match visible with
  | [] -> Logseq_el.nothing
  | tags ->
      let chips variant =
        List.mapi (fun i (tag, tuuid, ident, dbid) ->
          tag_chip ~key:(uuid ^ "-" ^ variant ^ "-" ^ string_of_int i)
            ~owner_uuid:uuid ~tag ~tuuid ~ident ~dbid) tags in
      view_that_fits ~key:("tags-" ^ uuid) ~orientation:`horizontal
        ~min_height:24 ~max_width:256 ~style_class:"block-tags"
        [ row ~key:"tags-inline" ~gap:4 ~cross:`center ~shrink:0. (chips "inline")
        ; row ~key:"tags-wrapped" ~gap:4 ~cross:`center ~flex_wrap:`wrap (chips "wrapped") ]



let content_wrap key (b : Model.block) children =
  let quote = b.block_display_type = Some "quote" in
  let color_props =
    match b.block_bg_color with
    | None -> []
    | Some color ->
        (if quote then [] else [ Ui_components.Prop.padding_horizontal 4 ])
        @ [ Ui_components.Prop.background (block_bg_css color) ]
        @ (if List.mem color ["yellow";"red";"pink";"green";"blue";"purple";"gray"] then []
           else [ Ui_components.Prop.foreground "white" ])
  in
  Ui_components.with_props
    ((if quote then
       [ Ui_components.Prop.position `relative
       ; Ui_components.Prop.padding_vertical 8
       ; Ui_components.Prop.padding_left 20
       ; Ui_components.Prop.padding_right 16
       ; Ui_components.Prop.background
           "var(--ls-page-blockquote-bg-color, var(--lx-gray-04))"
       ; Ui_components.Prop.foreground "var(--ls-page-blockquote-color)" ]
     else []) @ color_props)
    (row ~key:("cew-" ^ key) ~grow:1. ~min_width:0 ~gap:4 ~flex_wrap:`wrap
       ~margin_vertical:(if quote then 8 else 0)
       ~style_class:"block-content-or-editor-wrap"
       ~data_attrs:(match b.block_display_type with
         | Some dt -> [ ("data-node-type", dt) ]
         | None -> [])
       ((if quote then
           [ Ui_components.with_props
               [ Ui_components.Prop.position `absolute
               ; Ui_components.Prop.inset_left 0.
               ; Ui_components.Prop.inset_top 0.
               ; Ui_components.Prop.inset_bottom 0.
               ; Ui_components.Prop.pointer_enabled false ]
               (box ~key:"quote-border" ~width:4
                  ~background:
                    "var(--ls-page-blockquote-border-color, var(--lx-gray-05-alpha))"
                  []) ]
         else []) @ children))

(* -- row -- *)

(* the document listeners live in Editor_keys.install_once, which the
   entry points call after Ui_services install — Ui_services.* is
   unavailable at module-init time *)
let () = Asset_dom.install ()

let comments_row ?depth_signal ?(flat = false) ~scope ~depth ~editable ~library
    (bs : Model.block Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  let block = Signal.get bs in
  let uuid = Option.value block.block_uuid ~default:"" in
  let key = block_key block in
  let depth_signal = match depth_signal with
    | Some source -> source
    | None -> Signal.constant ctx.Lui_ui.ui_scheduler depth in
  let row_hover =
    if Ui_services.env_native_block_controls () then
      Some (Signal.state (Signal.signal_owner (S.collapse_sig ())) false)
    else None
  in
  (track_mounted_row ~scope block
    (with_editor_font
      (Ui_parts.string_prop Lui_protocol.StyleClass
        ~value:(reactive (fun (b : Model.block) selection drag ->
          row_class_str ~scope b (Option.value b.block_uuid ~default:"") selection drag)
          bs (S.selection_sig ()) (S.drag_sig ()))
        (column ~key:("ls-" ^ scope ^ "-" ^ key)
          ~accessibility_identifier:("ls-block-" ^ key) ~corner_radius:4
          ~padding_vertical:2
          ~background:(reactive (fun selection ->
              if S.is_selected_in_view ~scope uuid selection then "var(--ls-block-highlight-color)"
              else "transparent") (S.selection_sig ()))
          ~data_attrs:(reactive (fun (b : Model.block) collapse depth ->
              let attrs = row_attrs_of ~scope ~depth ~editable
                (Option.value b.block_uuid ~default:"") b collapse in
              if flat then ("data-cid", scope) :: attrs else attrs)
            bs (S.collapse_sig ()) depth_signal)
          [ row ~style_class:"block-main-container" ~gap:4 ~min_height:24
              ?on_pointer_enter:(Option.map (fun hover -> fun _ ->
                Signal.set hover true;
                Runtime.flush ()) row_hover)
              ?on_pointer_leave:(Option.map (fun hover -> fun _ ->
                Signal.set hover false;
                Runtime.flush ()) row_hover)
              [ reactive (control_wrap ?hover:row_hover ~flat ~depth ~scope ~collapse_scope:scope ~library uuid) bs
              ; column ~grow:1. ~min_width:0 [Comments_view.area_el ~scope bs] ] ])))))

let row_drop_indicators ~scope uuid =
  let zone = drag_target_zone ~scope uuid in
    [ reactive ~equal:(fun before after -> zone before = zone after) (fun drag ->
        match zone drag with
        | None -> Logseq_el.fragment []
        | Some target ->
          let offset, edge = match target with
            | Block_drag.Top -> 20., Ui_components.Prop.inset_top 0.
            | Block_drag.Sibling -> 20., Ui_components.Prop.inset_bottom 0.
            | Block_drag.Nested -> 48., Ui_components.Prop.inset_bottom 0. in
          Ui_components.with_props
           [ Ui_components.Prop.position `absolute
           ; Ui_components.Prop.inset_left offset
           ; Ui_components.Prop.inset_right 0.
           ; edge ]
           (Ui_parts.hit_transparent
              (box ~height:2 ~corner_radius:1 ~background:"var(--ls-link-text-color)" [])))
       (S.drag_sig ()) ]

let rec block_row
    ?(depth = 0) ?(scope = "main") ?(editable = true) ?(library = false)
    ?(virtualize = false) ?extras (b : Model.block) : t =

 Lui_elements.scoped (fun ctx ->
  S.ensure ctx;
  (* host fixups (stripped lui-node ids) — registered at first mount;
     module init runs before Ui_services.install so it can't live there *)
  Ui_services.dom_ensure_fixups ();
  (row_el ?extras ~depth ~editable:(editable && not (Ui_services.env_publishing ())) ~library ~virtualize scope b))


(* The title/editor row; properties, query results and children follow
   in the block shell. *)
and row_main ?page_title ?extras ?inherited_query ?(wide_order_gutter = false)
    ?(flat = false) ?(depth = 0) ~editable ~library ?threading ?active_chain scope (b : Model.block) : t =
 Lui_elements.scoped (fun ctx ->
  let uuid = Option.value b.block_uuid ~default:"" in
  let editing = editing_occurrence ctx ~scope uuid in
  let key = block_key b in
  let row_hover =
    if Ui_services.env_native_block_controls () then
      Some (Signal.state (Signal.signal_owner (S.collapse_sig ())) false)
    else None
  in
  let native_flat_simple =
    let resolved_title = S.title_for uuid b.Model.block_title in
    flat && Ui_services.env_paints_caret ()
    && b.Model.block_display_type = None
    && b.Model.block_asset_type = None
    && b.Model.block_heading = None
    && b.Model.block_bg_color = None
    && b.Model.block_hl_type = None
    && b.Model.block_ls_type <> Some "annotation"
    && not b.Model.block_is_query
    && not (Render.is_cards_block b)
    && Render.title_outer_kind b = Some `inline
    && Render_inline.plain_text ~allow_newlines:true resolved_title <> None
  in
  let right_items =
    if Comments.is_comments_area b then
      [ spacer ~key:("tags-" ^ uuid) [] ]
    else if b.Model.block_tags <> [] then
      [ tags_el uuid b ]
    else []
  in
  let right_data = Properties_area.block_right_data_signal ctx uuid in
  let line_height, line_offset = positioned_properties_line b in
  let right_side =
    [ reactive
        ~equal:(fun (a : Properties_state.area_data) (b : Properties_state.area_data) ->
          (a.right = []) = (b.right = []))
        (fun (d : Properties_state.area_data) ->
          if d.right = [] && right_items = [] then Logseq_el.nothing
          else
            row ~key:("br-" ^ key)
              ~style_class:"ls-block-right"
              ~min_height:line_height ~margin_top:line_offset ~gap:4 ~cross:`center
              ~data_attrs:
                [ ( "style"
                  , "flex-shrink:0;\
                 position:relative;\
                 align-self:flex-start" )
                ]
              (Properties_area.block_right_chips ~scope ~uuid :: right_items))
        right_data ]
  in
  let block_line =
    row ~key:("row-" ^ key)
      ~style_class:"block-row"
      ~grow:1. ~gap:4 ~cross:`start
      ~min_width:0
      ([ Properties_area.block_left_chips ~scope ~uuid ~page_title:false
           ~first_line:(Some (line_height, line_offset))
       ; (if Comments.is_comments_area b then
            Comments.area_view uuid b
          else
            let owner = match query_owner b with Some _ as owner -> owner | None -> inherited_query in
            let query_function = Option.map (fun owner context expression ->
              Views_view.watch_function ?page_title context ~owner expression) owner in
            content_or_editor ?page_title ?query_function
              ~editable ~editing uuid
              scope b)
       ]
      @ (match extras with None -> []
         | Some extras -> Option.to_list (extras.right_of_block b))
      @ right_side)
  in
  let content_cell =
    Ui_components.with_props
      [ Ui_components.Prop.padding_right 4 ]
      (if native_flat_simple then block_line
       else
         column ~key:("cei-" ^ key)
           ~style_class:"block-content-or-editor-inner"
           ~grow:1. ~min_width:0
           [ block_line ])
  in
  let content =
    (if native_flat_simple then [ content_cell ]
     else [ content_wrap key b [ content_cell ] ])
    @
    (* cljs .flex.flex-col.w-full inner column:
       .positioned-properties.block-below pills sit
       below the content-or-editor cell, before the
       reactions and the .ls-block-content-indent
       properties area *)
    [ Properties_area.block_below_pills ~scope ~uuid ]
  in
  let content =
    (* The flat native outliner lays these siblings out in its content column. *)
    if flat && Ui_services.env_paints_caret () then content
    else [column ~key:("col2-" ^ key) ~min_width:0
      [row ~key:("bmc-" ^ key) ~gap:8
        [column ~key:("col3-" ^ key) ~grow:1. ~min_width:0 content]]] in
  let reactions = match b.Model.block_db_id with
    | None ->
        if uuid <> "" then Hashtbl.replace optimistic_reaction_rows uuid ();
        []
    | Some _ ->
        let acknowledge_insert = Hashtbl.mem optimistic_reaction_rows uuid in
        if acknowledge_insert then Hashtbl.remove optimistic_reaction_rows uuid;
        [ Comments_view.reactions_el
            ~initial_reactions:(Comments_view.reaction_summary_of_block b)
            ~load_initially:(acknowledge_insert || not b.Model.block_reactions_loaded)
            uuid ]
  in
  (* data-has-heading feeds block.css selectors — rides ~data_attrs *)
  (row ~key:("main-" ^ key)
      ~style_class:"block-main-container" ~gap:4 ~min_height:24
        ?on_pointer_enter:(Option.map (fun hover -> fun _ ->
          Signal.set hover true;
          Runtime.flush ()) row_hover)
        ?on_pointer_leave:(Option.map (fun hover -> fun _ ->
          Signal.set hover false;
          Runtime.flush ()) row_hover)
        ~data_attrs:
          ((match block_heading_lvl b with
            | Some lvl -> [ ("data-has-heading", string_of_int lvl) ]
            | None -> []))
        [ control_wrap ?hover:row_hover ~editing ?threading ?active_chain ~wide_order_gutter
            ~flat ~depth ~scope ~collapse_scope:scope ~library uuid b
        ; column ~key:("col-" ^ key) ~grow:1. ~min_width:0
            (content @ reactions)
        ]))

and row_el ?extras ~depth ~editable ~virtualize ?threading ?active_chain scope ~(library : bool)
    (b : Model.block) : t =

  let uuid = Option.value b.block_uuid ~default:"" in
  if b.Model.block_is_comments_area then
    (Lui_elements.scoped (fun ctx -> (comments_row ~scope ~depth ~editable ~library
      (Signal.constant ctx.Lui_ui.ui_scheduler b))))
  else
  let key = block_key b in
  let has_children = S.children_of b <> [] in
  (* the reload key is scope-namespaced: the same block uuid renders in the
     main list, sidebars, previews and embeds simultaneously, and a bare
     ls-<uuid> key makes those distinct rows claim each other's DOM node *)
  track_mounted_row ~scope b
    (with_editor_font
    (Ui_parts.string_prop Lui_protocol.StyleClass
      ~value:(reactive (row_class_str ~scope b uuid) (S.selection_sig ()) (S.drag_sig ()))
    (Ui_components.with_props [ Ui_components.Prop.position `relative ]
    (column ~key:("ls-" ^ scope ^ "-" ^ key)
       ~accessibility_identifier:("ls-block-" ^ key)
       ~padding_vertical:2
       ~transition:Ui_components.block_transition
       (* .ls-block.selected paints --ls-block-highlight-color on web
          (lui-core.css) — classes don't paint on native so the fill
          rides a typed background signal; the matching `rounded` is
          only visible while the fill shows *)
       ~corner_radius:4
       ~data_attrs_signal:(row_attrs_sig ~scope ~depth ~editable uuid b)
    ([ row_main ?extras ~depth ~editable ~library ?threading ?active_chain scope b
    ; (* .ls-block-content-indent: block properties area + block-below
         pills, sibling of .block-main-container *)
      Properties_area.block_area ~scope ~uuid
    ; (* cljs custom-query* — the live query shell sits below
         .block-main-container, not inside the title row. A collapsed
         block never mounts it: folding a query stops it executing. *)
      (if S.has_query_body b then
         Lui_elements.scoped (fun ctx ->
           if_
             ~test:(Logseq_el.own ctx
                      (Signal.map
                         (fun v ->
                           not
                             (effective_collapsed_cv ~scope uuid
                                b.block_default_collapsed v))
                         (S.collapse_sig ())))
             (Render.query_below_el uuid))
       else Logseq_el.nothing)
    ] @ (match extras with None -> [] | Some extras -> Option.to_list (extras.below_block b))
      @ [ (if has_children && not (Comments.is_comments_area b) then
         children_el ?extras ~depth ~editable ~library ~virtualize uuid scope b
       else Logseq_el.nothing)
    ] @ row_drop_indicators ~scope uuid)))))

(* keyed-row variant of row_el: the .ls-block shell is a stable node
   (keyed reconcile needs a node per item) and the content inside it is
   rebuilt only when the row's own block record changes *)
and row_sig ?page_title ?extras ?depth_signal ~inherited_query ?wide_order_gutter
    ?(flat = false) ~depth ~editable ~library ~virtualize ?threading ?active_chain scope
    (bs : Model.block Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  let b0 = Signal.get bs in
  let key = block_key b0 in
  let wide_order_gutter = match wide_order_gutter with
    | Some signal -> signal
    | None -> Signal.constant ctx.Lui_ui.ui_scheduler false in
  let depth_signal = match depth_signal with
    | Some source -> source
    | None -> Signal.constant ctx.Lui_ui.ui_scheduler depth in
  (* the record isn't the only input to row_main: Render resolves
     [[uuid]]/((uuid))/#[[uuid]] refs through Render_inline's pull cache
     at mount, and an untouched record keeps its mount on every
     publish. Pair the invalidation gens in and remount only when a uuid
     this row mentions was invalidated since it last painted *)
  (* remount iff a uuid the row renders was (re)invalidated since the
     last paint — per-uuid gens compare [ia]@[ib] so re-touching a
     previously invalidated entity still remounts *)
  let gen_bumped (b : Model.block) ia ib =
    let module Gens = Render_inline.Uuid_gens in
    let uuid = Option.value b.Model.block_uuid ~default:"" in
    (* the painted title — committed-buffer overrides paint before the
       worker's canon row lands, so the stored block_title can be "" *)
    let title = S.title_for uuid b.Model.block_title in
    List.exists (fun u ->
      match Gens.find_opt u ib with
      | Some _ as current -> Gens.find_opt u ia <> current
      | None -> false)
      b.Model.block_tag_uuids
    || ((String.contains title '[' || String.contains title '(')
        && Gens.exists
          (fun u g ->
            Gens.find_opt u ia <> Some g
            && (contains_sub title ("[[" ^ u ^ "]]")
                || contains_sub title ("((" ^ u ^ "))")))
          ib)
  in
  (track_mounted_row ~scope b0
    (with_editor_font
    (Ui_parts.string_prop Lui_protocol.StyleClass
      ~value:(reactive (fun (b : Model.block) selection drag ->
        row_class_str ~scope b (Option.value b.block_uuid ~default:"") selection drag)
        bs (S.selection_sig ()) (S.drag_sig ()))
    (Ui_components.with_props [ Ui_components.Prop.position `relative ]
    (column ~key:("ls-" ^ scope ^ "-" ^ key)
       ~accessibility_identifier:("ls-block-" ^ key)
       ~padding_vertical:2
       ~transition:(if flat && Ui_services.env_native_block_controls () then
         "transform 0.3s ease" else Ui_components.block_transition)
       ~corner_radius:4
       ~data_attrs:(reactive (fun (b : Model.block) collapse depth ->
           let attrs = row_attrs_of ~scope ~depth ~editable
             (Option.value b.block_uuid ~default:"") b collapse in
           if flat then ("data-cid", scope) :: attrs else attrs)
         bs (S.collapse_sig ()) depth_signal)
    (let render_inputs = Logseq_el.own ctx
       (Signal.map2 (fun b (_tick : int) ->
         let g, i = Render_inline.invalidation () in
         (b, g, i))
         bs (S.invalidation_sig ())) in
    let route_inputs = Logseq_el.own ctx
      (Signal.map2 (fun (b, g, i) query -> b, g, i, query) render_inputs inherited_query) in
    [ reactive
        ~equal:
          (fun ((a : Model.block), ga, ia, qa, wa) ((b : Model.block), gb, ib, qb, wb) ->
          a == b && ga = gb && qa = qb && wa = wb && not (gen_bumped a ia ib))
        (fun ((b : Model.block), _g, _i, inherited_query, wide_order_gutter) ->
          row_main ?page_title ?extras ?inherited_query ~wide_order_gutter
            ~flat ~depth ~editable ~library ?threading ?active_chain scope b)
        (Logseq_el.own ctx
           (Signal.map2 (fun (b, g, i, inherited_query) wide ->
              b, g, i, inherited_query, (b.Model.block_order_list = Some "number" && wide))
              route_inputs wide_order_gutter))
    ; Properties_area.block_area ~scope
        ~uuid:(Option.value b0.Model.block_uuid ~default:"")
    ; (* the query/cards shell keys off the live block record — a block
         that becomes a query/cards block after mount (title or property
         edit) republishes bs and mounts the section instead of keeping
         the mount-time b0 snapshot *)
      Lui_elements.if_
        ~test:
          (Logseq_el.own ctx
             (Signal.map
                (fun (b : Model.block) ->
                  S.has_query_body b
                  || (match extras with
                      | Some extras -> Option.is_some (extras.below_block b)
                      | None -> false))
                bs))
        (reactive (fun (b : Model.block) ->
           column
             ((if S.has_query_body b then
                 let uuid = Option.get b.block_uuid in
                 [ if_ ~test:(reactive (fun v ->
                       not (effective_collapsed_cv ~scope uuid b.block_default_collapsed v))
                       (S.collapse_sig ()))
                     (Render.query_below_el ?page_title uuid) ]
               else [])
              @ (match extras with None -> []
                 | Some extras -> Option.to_list (extras.below_block b)))) bs)
    ]
      @ (if flat then []
         else [ row_children ?extras ~inherited_query ~depth ~editable ~library ~virtualize scope bs ])
      @ row_drop_indicators ~scope
          (Option.value b0.Model.block_uuid ~default:""))))))))

and row_children ?extras ~inherited_query ~depth ~editable ~library ~virtualize scope
    (bs : Model.block Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  (* gate only on show/hide: children membership changes go through the
     keyed list inside children_dom — remounting the whole subtree on
     every splice (indent/outdent/collapse-adjacent edits) rebuilt
     ~110 nodes per op. Owned into the row's scope so the map2's
     subscription on the shared collapse_sig dies with the row *)
  let show_sig =
    Logseq_el.own ctx
      (Signal.map2
         (fun (b : Model.block) (v : S.collapse_view) ->
           let uuid = Option.value b.block_uuid ~default:"" in
           not
             (effective_collapsed_cv ~scope uuid b.block_default_collapsed v
             || Comments.is_comments_area b
             || S.children_of b = []))
         bs (S.collapse_sig ()))
  in
  let b = Signal.get bs in
  let uuid = Option.value b.block_uuid ~default:"" in
  let inherited_query =
    Logseq_el.own ctx (Signal.map2 (fun block parent ->
      match query_owner block with Some _ as owner -> owner | None -> parent)
      bs inherited_query)
  in
  (if_ ~test:show_sig
    (children_dom ?extras ~inherited_query ~depth ~editable ~library ~virtualize uuid scope bs)))

and block_row_sig
    ?(depth = 0) ?(scope = "main") ?(editable = true) ?(library = false)
    ?(virtualize = false) ?depth_signal ?(flat = false) ?page_title ?extras ?inherited_query
    ?threading ?active_chain ?wide_order_gutter
    (bs : Model.block Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  S.ensure ctx;
  let inherited_query = match inherited_query with
    | Some source -> source
    | None -> Signal.constant ctx.Lui_ui.ui_scheduler None in
  (reactive
     ~equal:(fun (a : Model.block) (b : Model.block) ->
       a.Model.block_is_comments_area = b.Model.block_is_comments_area)
     (fun (b : Model.block) ->
       if b.Model.block_is_comments_area then
         comments_row ?depth_signal ~flat ~scope ~depth ~editable ~library bs
       else
         row_sig ?page_title ?extras ?depth_signal ~inherited_query ?wide_order_gutter ~flat ~depth
           ~editable:(editable && not (Ui_services.env_publishing ())) ~library ~virtualize ?threading ?active_chain scope bs)
     bs))

(* rough rendered height of an unmounted subtree — cljs
   estimate-children-height: a fixed 32px row height per descendant,
   counting through loaded children slots up to depth 8 *)
and estimate_children_height (b : Model.block) : float =
  let rec count depth acc (bs : Model.block list) =
    if depth >= 8 then acc + List.length bs
    else
      List.fold_left
        (fun a c -> count (depth + 1) (a + 1) (S.children_of c))
        acc bs
  in
  float_of_int (count 0 0 (S.children_of b)) *. 32.

(* the content of .block-children: cljs virtualizable-block-list is the
   render-children at every nesting level — a sibling list of >=64 gets
   its own windowed list inside .blocks-list-wrap *)
and child_list ?extras ?inherited_query ~depth ~editable ~library ~virtualize uuid scope
    (bs : Model.block Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  let kids = S.children_of (Signal.get bs) in
  let wide_order_gutter = Logseq_el.own ctx
    (Signal.map (fun b -> List.exists (uses_wide_order_gutter ~library) (S.children_of b)) bs) in
  (box ~key:("blw-" ^ uuid) ~style_class:"blocks-list-wrap"
    ~data_attrs:
      (("data-level", string_of_int (depth + 1))
       :: (if List.length kids >= 64 then
             [ ("data-virtuoso-scroller", "true") ]
           else []))
    (if Lui_ui.host ctx = Lui_protocol.GenericHost then
       [ Lazy_children.lazy_rows ~key:block_key ~cmp:String.compare
           ~active_key:(Some (Logseq_el.own ctx
             (Signal.map (function
               | Some (uuid, target_scope) when target_scope=scope -> Some uuid
               | _ -> None) (S.editing_target_sig ()))))
           ~estimate_height:(fun block -> 32. +. estimate_children_height block)
           ~mount:(block_row_sig ?extras ?inherited_query ~depth:(depth + 1) ~scope ~editable
                     ~library ~virtualize ~wide_order_gutter)
           (Logseq_el.own ctx (Signal.map S.children_of bs)) ]
     else if virtualize && List.length kids >= 64 then
       [ Virt_list.list ~key_of:block_key ~estimate_size:(fun _ -> 32.)
           ~initial_rows:48
           ~render:(fun block ->
             block_row_sig ?extras ?inherited_query ~scope ~editable ~depth:(depth + 1)
               ~library ~virtualize ~wide_order_gutter:(Signal.constant ctx.Lui_ui.ui_scheduler true)
               (Signal.constant ctx.Lui_ui.ui_scheduler block))
           (Array.of_list kids) ]
     else
       (* keyed like the top-level list: indent/outdent/move splices a
          row in or out and only that row's node moves — siblings keep
          their DOM identity instead of the whole subtree remounting *)
       [ Lui_elements.keyed
           ~source:(Logseq_el.own ctx (Signal.map S.children_of bs))
           ~key:block_key ~cmp:String.compare
           ~mount:(block_row_sig ?extras ?inherited_query ~depth:(depth + 1) ~scope ~editable
                     ~library ~virtualize ~wide_order_gutter) ])))

and children_dom ?extras ~inherited_query ~depth ~editable ~library ~virtualize uuid scope
    (bs : Model.block Signal.signal) : t =
  let b = Signal.get bs in
  children_container ~library uuid bs
    (if virtualize then
       column ~grow:1. ~min_width:0
         [ Lazy_children.lazy_children ~key:("clist-" ^ uuid) ~uuid
             ~min_height:(estimate_children_height b)
             ~render:(fun () ->
               child_list ?extras ~inherited_query ~depth ~editable ~library ~virtualize uuid scope bs) ]
     else
       column ~key:("clist-" ^ uuid) ~style_class:"block-children" ~grow:1. ~min_width:0
         [ child_list ?extras ~inherited_query ~depth ~editable ~library ~virtualize uuid scope bs ])

and children_el ?extras ~depth ~editable ~library ~virtualize uuid scope
    (b : Model.block) : t =
 Lui_elements.scoped (fun ctx ->
  let bs = Signal.constant ctx.Lui_ui.ui_scheduler b in
  let inherited_query = Signal.constant ctx.Lui_ui.ui_scheduler
    (query_owner b) in
  (if_
    ~test:
      (Logseq_el.own ctx
         (Signal.map
            (fun v ->
              not
                (effective_collapsed_cv ~scope uuid
                   b.block_default_collapsed v))
            (S.collapse_sig ())))
    (children_dom ?extras ~inherited_query ~depth ~editable ~library ~virtualize uuid scope bs)))

(* Snapshot rows own a separate editing scope from the main outliner. *)
and block_row_static ?(depth = 0) ?(library = false) ?(siblings = [])
    ?(wide_order_gutter = false) ?highlight ~collapse_scope
    ~persist_collapse (b : Model.block) : t =
 Lui_elements.scoped (fun ctx ->
  (* references rows can be the first block render on a page (journals
     refresh mounts ref rows before any editable row) — the state must
     exist before the per-row signals below *)
  S.ensure ctx;
  (let uuid = Option.value b.block_uuid ~default:"" in
  let editing = editing_occurrence ctx ~scope:collapse_scope uuid in
  let editable = not (Ui_services.env_publishing ()) in
  if depth = 0 && editable then begin
    let remove = S.register_block_source ~scope:collapse_scope ~kind:S.Outliner (fun () -> [b]) in
    Signal.on_dispose ctx.Lui_ui.ui_scope remove
  end;
  let on_toggle () =
    Editor_actions.exit_edit ~select:false;
    Editor_actions.toggle_collapse_block ~scope:collapse_scope
      ~persist:persist_collapse b
  in
  let key = block_key b in
  let has_children = b.block_children <> [] in
  let line_height, line_offset = positioned_properties_line b in
  let narrow, measure_width =
    if b.block_tags = [] then Signal.constant ctx.ui_scheduler false, None
    else
      let viewport = Ui_services.viewport_width_signal
        ~scheduler:ctx.ui_scheduler ~scope:ctx.ui_scope in
      let narrower_column = Signal.state ctx.ui_scheduler false in
      let narrow = Logseq_el.own ctx (Signal.map2 (fun viewport column ->
        viewport <= 600. || column) viewport (Signal.value narrower_column)) in
      narrow, Some (fun (frame : Lui_event_payloads.frame) ->
        if frame.width > 0. then begin
          let value = frame.width <= 600. in
          if Signal.get_state narrower_column <> value then Runtime.signal_set narrower_column value
        end) in
  let row_hover =
    if Ui_services.env_native_block_controls () then
      Some (Signal.state (Signal.signal_owner (S.collapse_sig ())) false)
    else None
  in
  track_mounted_row ~scope:collapse_scope b
    (with_editor_font
    (Ui_parts.string_prop Lui_protocol.StyleClass
      ~value:(reactive (row_class_str ~scope:collapse_scope b uuid) (S.selection_sig ()) (S.drag_sig ()))
    (column ~key:("rfs-" ^ key)
       ~accessibility_identifier:("ls-block-" ^ key)
       ~padding_vertical:2
       ~transition:Ui_components.block_transition
       ~data_attrs:(reactive (fun view -> ("data-cid",collapse_scope) ::
         row_attrs_of ~scope:collapse_scope ~depth ~editable uuid b view) (S.collapse_sig ()))
    [ row ~key:("main-" ^ key)
        ~style_class:"block-main-container" ~gap:4
        ?on_pointer_enter:(Option.map (fun hover -> fun _ ->
          Signal.set hover true;
          Runtime.flush ()) row_hover)
        ?on_pointer_leave:(Option.map (fun hover -> fun _ ->
          Signal.set hover false;
          Runtime.flush ()) row_hover)
        ~data_attrs:(heading_attrs b)
        [ control_wrap ?hover:row_hover ~editing ~on_toggle ~siblings ~wide_order_gutter
            ~depth ~scope:collapse_scope ~collapse_scope ~library uuid b
        ; column ~key:("col-" ^ key) ~grow:1. ~min_width:0
            [ column ~key:("col2-" ^ key) ~min_width:0
                [ row ~key:("bmc-" ^ key) ~min_width:0
                     ~gap:8
                    [ column ~key:("col3-" ^ key) ~grow:1. ~min_width:0
                        [ content_wrap key b
                            [ Ui_components.with_props [Ui_components.Prop.padding_right 4]
                              (column ~key:("cei-" ^ key) ~grow:1. ~min_width:0
                                ~style_class:"block-content-or-editor-inner"
                                [ row ~key:("row-" ^ key)
                                    ~style_class:"block-row"
                                    ~grow:1. ~min_width:0 ~gap:4
                                    ~cross:`stretch
                                    ~orientation:(reactive (fun narrow ->
                                      if narrow then `vertical else `horizontal) narrow)
                                    ?on_frame:measure_width
                                    [ row ~gap:4 ~grow:1. ~min_width:0 ~cross:`start
                                        [ Properties_area.block_left_chips ~scope:"reference" ~uuid ~page_title:false
                                            ~first_line:(Some (line_height, line_offset))
                                        ; content_or_editor ?highlight ~editable ~editing uuid collapse_scope b ]
                                    ; Ui_parts.int_prop Lui_protocol.MinHeight
                                        ~value:(reactive (fun narrow -> if narrow then 24 else line_height) narrow)
                                      (Ui_parts.int_prop Lui_protocol.MarginTop
                                        ~value:(reactive (fun narrow -> if narrow then 0 else line_offset) narrow)
                                      (row ~key:("br-" ^ key)
                                        ~style_class:"ls-block-right"
                                        ~min_width:0 ~shrink:0. ~gap:4
                                        ~cross:(if line_height = 24 then `start else `center)
                                        ~data_attrs:
                                          [ ( "style"
                                            , "flex-shrink:0;\
                                               position:relative;\
                                               align-self:flex-start" )
                                          ]
                                        [ (* cljs .ls-block-right order:
                                             positioned-properties
                                             :block-right then tag chips *)
                                          Properties_area.block_right_chips ~scope:"reference"
                                            ~uuid
                                        ; tags_el uuid b
                                        ]))
                                    ]
                                ])
                            ]
                        ; (* same as row_main: block-below pills under
                             the content cell — list-view rows render
                             these (Rating/Published/Finished) *)
                          Properties_area.block_below_pills ~scope:collapse_scope ~uuid
                        ]
                    ]
                ]
            ; (match b.Model.block_db_id with
               | None -> Logseq_el.nothing
               | Some _ ->
                   Comments_view.reactions_el
                     ~initial_reactions:(Comments_view.reaction_summary_of_block b)
                     ~load_initially:(not b.Model.block_reactions_loaded) uuid)
            ]
        ]
    ; Properties_area.block_area ~scope:"reference" ~uuid
    ; (if has_children then
         children_static_el ~depth ~library ?highlight ~collapse_scope
           ~persist_collapse ~on_toggle uuid b
       else Logseq_el.nothing)
    ])))))

and children_static_el ~depth ~library ?highlight ~collapse_scope
    ~persist_collapse ~on_toggle uuid (b : Model.block) : t =
 Lui_elements.scoped (fun ctx ->
  let bs = Signal.constant ctx.Lui_ui.ui_scheduler b in
  let collapsed = Logseq_el.own ctx (collapsed_sig ~scope:collapse_scope b) in
  (if_ ~test:(reactive not collapsed)
    (children_container ~on_toggle ~library uuid bs
       (column ~key:("clist-" ^ uuid) ~style_class:"block-children" ~grow:1. ~min_width:0
          (let wide_order_gutter = List.exists (uses_wide_order_gutter ~library) b.block_children in
           List.map
             (block_row_static ~depth:(depth + 1) ~library ~siblings:b.block_children ~wide_order_gutter ?highlight
                ~collapse_scope ~persist_collapse)
             b.block_children)))))


(* views_table renders list rows through this hook — it cannot import
   the blocks layer directly (cycle via comments -> render -> views) *)
let () =
  Render_state.block_row_static :=
    (fun ?highlight ~collapse_scope ~persist_collapse b ->
      block_row_static ?highlight ~collapse_scope ~persist_collapse b)

(* Named signal arguments let a projected row borrow its live block and
   depth through the reactive prop form without remounting its editor. *)
let projected_block_row ~page_title ~extras ~scope ~library ~depth_signal ~inherited_query_signal ~threading ~active_chain ~source =
  block_row_sig ?page_title ~extras ~scope ~library ~flat:true ~depth_signal
    ~inherited_query:inherited_query_signal ~threading ~active_chain source
