(* Table/list/gallery body rendering for views — mirrors
   components/views.cljs + shui table/core.cljc DOM contract.

   Declarative: every producer returns a Lui_elements.t. Rows stream in
   through `keyed`/`Virt_list` item arrays derived from the inst's vstate
   signal; per-row state (selection, hover, collapsed groups) binds via
   reactive props — no imperative rebuilds. Overlay surfaces (menus,
   dialogs) mount imperatively through Views_popup. *)

module D = Logseq_el
module I = I18n
module V = Views_state
module Wr = Views_wire
module W = Wire
module P = Views_popup
module L = Lui_protocol

type t = Lui_elements.t

open Lui_elements

let if_ = Lui_elements.if_
let keyed = Lui_elements.keyed
let sig_of (inst : V.inst) : V.vstate Signal.signal =
  (Signal.value (inst.V.st))
let refresh inst = (V.ops ()).V.o_refresh inst

(* Portable view glyphs retain their semantic ls-icon-* markers. *)
let icon_el ?(cls = "") name : t =
  icon ~name:(Icons.name_ref name) ~point_size:16
    ~style_class:
      ("ls-icon-" ^ name ^ if cls = "" then "" else " " ^ cls)
    []

(* ---------- columns ---------- *)

let is_page_row blk =
  match W.get blk "block/name" with Some _ -> true | _ -> false

let column_of_property (p : W.t) : V.column option =
  match Wr.ident_of_value (Option.value (W.get p "db/ident") ~default:W.Nil)
  with
  | Some ident -> (
      let ty =
        match
          Wr.ident_of_value
            (Option.value (W.get p "logseq.property/type") ~default:W.Nil)
        with
        | Some t -> t
        | None -> "default"
      in
      let skip =
        List.mem ident
          [ "logseq.property/hide?"; "logseq.property/built-in?"
          ; "logseq.property.class/properties"; "logseq.property.asset/checksum"
          ; "logseq.property/created-from-property"; "block/created-at"
          ; "block/updated-at"; "block/order"; "block/collapsed?" ]
        || ty = "map" || ty = "entity"
      in
      if skip then None
      else
        let fallback =
          Option.value (W.map_get_string p "block/title") ~default:ident
        in
        Some
          { V.c_id = ident
          ; c_name = I.built_in_display_title ~ident ~fallback ()
          ; c_type = ty
          ; c_prop = Some p
          ; c_disable_hide = false
          ; c_many =
              (match
                 Wr.ident_of_value
                   (Option.value (W.get p "db/cardinality") ~default:W.Nil)
               with
               | Some "db.cardinality/many" -> true
               | _ -> false)
          })
  | None -> None

let builtin_column id name ty ?(disable_hide = false) ?(many = false) ()
    : V.column =
  { V.c_id = id; c_name = name; c_type = ty; c_prop = None
  ; c_disable_hide = disable_hide; c_many = many }

let select_column () : V.column =
  builtin_column "select" (I.t "view.table/select-column") "default" ~disable_hide:true ()

(* cljs views.cljs keeps the :id column in `columns` but unconditionally
   hides it in `visible-columns` (assoc :id false) — never added here *)

let title_column () : V.column =
  builtin_column "block/title" (I.t "view.table/name-column") "node" ~disable_hide:true ()

(* all_pages.cljs uses (t :page/name) — "Page name" — for its title column *)
let page_title_column () : V.column =
  builtin_column "block/title" (I.t "view.table/group-page-name") "string" ()

let tags_column () : V.column =
  builtin_column "block/tags" (I.t "property.built-in/tags") "node" ~many:true ()

let add_property_width = 160
let handle_width = 10

(* cljs get-column-size defaults *)
let column_size (c : V.column) =
  match c.V.c_id with
  | "select" -> 32
  | "id" -> 48
  | "logseq.property/query" -> 400
  | "block/title" | "block/name" -> 360
  | "block/created-at" | "block/updated-at" -> 160
  | "add-property" -> add_property_width
  | _ -> 180

let sized_width (s : V.vstate) (c : V.column) =
  let width prefix =
    match V.Smap.find_opt c.c_id s.sized with
    | Some _ as saved -> saved
    | None -> V.Smap.find_opt c.c_id prefix in
  match s.table_resize with
  | Some r when r.resize_view = s.view_uuid && r.resize_preview <> r.resize_width ->
      if r.resize_column = c.c_id then Some r.resize_preview else width r.resize_prefix
  | _ -> width s.table_flex_widths

let column_width (s : V.vstate) (c : V.column) =
  if c.V.c_id = "id" then 48
  else Option.value (sized_width s c) ~default:(column_size c)

let bind_width ~width_signal elem =
  Ui_parts.int_prop L.WidthValue ~value_signal:width_signal
    (Ui_parts.int_prop L.MinWidth ~value_signal:width_signal elem)

let is_node_table (inst : V.inst) =
  match inst.V.kind with
  | V.KTagPage _ | V.KPropertyPage _ -> true
  | _ -> false

let flex_column inst c =
  if inst.V.kind = V.KAllPages then
    (* Native horizontal scrolling uses the natural widths of all columns. *)
    not Platform.desktop &&
    (c.V.c_id = "block/title" || c.V.c_id = "block/tags" || c.V.c_id = "block.temp/refs-count")
  else is_node_table inst && c.V.c_id <> "select"

(* Tag and property views can grow many property columns.  Their default
   columns share the available width by grow weight instead of imposing
   fixed pixel widths that clip the trailing columns; explicitly resized
   columns keep their pixel width and grow weight zero. *)
let column_layout_width (inst : V.inst) (s : V.vstate) (c : V.column) =
  if flex_column inst c then
    match sized_width s c with
    | Some width -> width
    | None -> 0
  else column_width s c

let node_column_weight inst (c : V.column) =
  match c.V.c_id with
  | "block/title" when inst.V.kind = V.KAllPages -> 500
  | "block.temp/refs-count" when inst.V.kind = V.KAllPages -> 110
  | "block/title" -> 300
  | "block/created-at" | "block/updated-at" -> 260
  | _ -> if c.V.c_type = "datetime" then 260 else 165

let node_column_min_width (c : V.column) =
  match c.V.c_id with
  | "block/title" -> 180
  | "block/created-at" | "block/updated-at" -> 150
  | _ -> if c.V.c_type = "datetime" then 150 else 110

let column_layout_min_width (inst : V.inst) (s : V.vstate) (c : V.column) =
  if flex_column inst c then
    match sized_width s c with
    | Some width -> width
    | None -> node_column_min_width c
  else column_layout_width inst s c

let bind_column_layout inst c ~width_signal elem =
  let elem =
    Ui_parts.int_prop L.WidthValue ~value_signal:width_signal
      (Ui_parts.int_prop L.MinWidth
         ~value:(reactive (fun s -> column_layout_min_width inst s c) (sig_of inst)) elem)
  in
  if flex_column inst c then
    Ui_parts.float_prop L.GrowValue
      ~value:(reactive (fun width ->
        if width <> 0 then 0.
        else float_of_int (node_column_weight inst c)) width_signal)
      elem
  else elem

let with_column_width inst c elem =
  bind_width ~width:(reactive (fun s -> column_width s c) (sig_of inst)) elem

let with_header_column_width inst c elem =
  bind_column_layout inst c
    ~width_signal:(reactive (fun s -> column_layout_width inst s c) (sig_of inst))
    elem

let inner_cell children =
  Ui_components.with_props [ Ui_components.Prop.overflow `hidden ]
    (row ~cross:`center ~grow:1. ~height:32 ~padding_horizontal:8 ~min_width:0 children)

let created_column () : V.column =
  builtin_column "block/created-at" (I.t "page/created-at") "datetime" ()

let updated_column () : V.column =
  builtin_column "block/updated-at" (I.t "page/updated-at") "datetime" ()

let page_column () : V.column = builtin_column "block/page" (I.t "view.table/page") "node" ()

let refs_count_column () : V.column =
  builtin_column "block.temp/refs-count" (I.t "page/backlinks") "number" ()

(* build-columns port *)
let titleize_ident ident =
  let tail =
    match String.rindex_opt ident '/' with
    | Some i -> String.sub ident (i + 1) (String.length ident - i - 1)
    | None -> ident
  in
  String.split_on_char '-' tail
  |> List.map (fun s ->
         if s = "" then s
         else String.make 1 (Char.uppercase_ascii s.[0])
              ^ String.sub s 1 (String.length s - 1))
  |> String.concat " "

(* bare-ident column for query-result `properties` (keyword list) *)
let column_of_ident (s : V.vstate) (ident : string) : V.column option =
  match ident with
  | "block/title" | "block/uuid" | "block/name" | "db/id" | "block/parent"
  | "block/left" | "block/refs" | "block/path-refs" | "block/link"
  | "block/format" | "block/properties" | "block/properties-order"
  | "block/properties-text-values" | "block/pre-block?" | "block/order"
  | "block/collapsed?" | "block/created-at" | "block/updated-at"
  | "block/page" -> None
  | "block/tags" ->
      Some
        { (builtin_column "block/tags" (I.t "property.built-in/tags") "node" ()) with
          V.c_many = true }
  | "block/journal-day" ->
      let fallback = titleize_ident ident in
      Some
        (builtin_column ident
           (I.built_in_display_title ~ident ~fallback ())
           "raw-number" ())
  | "logseq.property/type" ->
      (match Hashtbl.find_opt s.V.all_props ident with
       | Some p -> column_of_property p
       | None -> Some (builtin_column ident (I.t "property.built-in/type") "default" ()))
  | _ when
      List.mem ident
        [ "logseq.property/hide?"; "logseq.property/built-in?"
        ; "logseq.property.class/properties"; "logseq.property.asset/checksum"
        ; "logseq.property/created-from-property" ] -> None
  | _ -> (
      match Hashtbl.find_opt s.V.all_props ident with
      | Some p -> column_of_property p
      | None ->
          let fallback = titleize_ident ident in
          Some
            (builtin_column ident
               (I.built_in_display_title ~ident ~fallback ())
               "default" ()))

let sort_query_columns (s : V.vstate) cols =
  let order (c : V.column) =
    match c.V.c_prop with
    | Some p -> W.get p "block/order"
    | None -> (
        match Hashtbl.find_opt s.V.all_props c.V.c_id with
        | Some p -> W.get p "block/order"
        | None -> None)
  in
  List.stable_sort
    (fun a b ->
       match order a, order b with
       | None, None -> 0
       | None, Some _ -> -1
       | Some _, None -> 1
       | Some (W.String left), Some (W.String right) -> String.compare left right
       | Some _, Some _ -> 0)
    cols

let build_columns ?state (inst : V.inst) (properties : W.t list) : V.column list =
  let s = match state with Some s -> s | None -> V.get inst in
  let props = List.filter_map column_of_property properties in
  let with_tags =
    if List.exists (fun c -> c.V.c_id = "block/tags") props then props
    else
      (* cljs build-columns conjs the synthetic tags property onto the seq
         produced by remove, which prepends it before schema properties. *)
      [{ (builtin_column "block/tags" (I.t "property.built-in/tags") "node" ()) with
        V.c_many = true }]
      @ props
  in
  match inst.V.kind with
  | V.KAllPages ->
      [ select_column (); page_title_column (); updated_column (); refs_count_column ()
      ; tags_column (); created_column () ]
  | V.KTagPage _ | V.KPropertyPage _ ->
      (* cljs objects.cljs: Asset-class tag pages get a "File" column
         before the logseq property columns *)
      [ (select_column ()); (title_column ()) ]
      @ (if s.V.asset_class
         then
           [ builtin_column "file" (I18n.t "file/label") "default"
               ~disable_hide:true () ]
         else [])
      @ with_tags
      @ [ (created_column ()); (updated_column ()); (page_column ()) ]
  | V.KLinkedRefs | V.KUnlinkedRefs ->
      (* cljs build-columns [] {:add-page-column? true} — the "#" index
         column is a cljs-only display column (visible_columns drops
         "id") *)
      [ (select_column ()); (title_column ()) ] @ with_tags
      @ [ (created_column ()); (updated_column ()); (page_column ()) ]
  | V.KQuery _ ->
      (* cljs get-query-columns: build-columns over view-data :properties
         (idents); created/updated only when pulled for advanced queries *)
      let qcols = sort_query_columns s (List.filter_map (column_of_ident s) s.V.query_idents) in
      let tail =
        if s.V.is_advanced then []
        else [ (created_column ()); (updated_column ()) ]
      in
      [ (select_column ()); (title_column ()) ] @ qcols @ tail
      @ (if s.V.is_advanced
         then
           (if List.mem "block/created-at" s.V.query_idents
            then [ (created_column ()) ] else [])
           @ (if List.mem "block/updated-at" s.V.query_idents
              then [ (updated_column ()) ] else [])
         else [])

let visible_columns (s : V.vstate) =
  let hidden = V.effective_hidden s in
  let cols =
    List.filter
      (fun c ->
        c.V.c_id <> "id" && (not (Ui_services.env_publishing ()) || c.V.c_id <> "select")
        && not (V.Sset.mem c.V.c_id hidden))
      s.V.columns
  in
  match s.V.ordered with
  | [] -> cols
  | ord ->
      let ord = "select" :: List.filter (fun id -> id <> "select") ord in
      let firsts =
        List.filter_map
          (fun id -> List.find_opt (fun c -> c.V.c_id = id) cols)
          ord
      in
      firsts
      @ List.filter
          (fun c -> not (List.mem c.V.c_id ord))
          cols

(* The rendered row puts the checkbox and pinned property cells first. *)
let is_pinned (s : V.vstate) (c : V.column) =
  c.V.c_id = "select" || c.V.c_id = "id" || V.Sset.mem c.V.c_id s.V.pinned

(* ---------- cell values ---------- *)

let pad2 n =
  if n < 10 then "0" ^ string_of_int n else string_of_int n

(* cljs date/int->local-time-2 → "yyyy-MM-dd HH:mm" local *)
let fmt_date ms =
  let d = Js.Date.fromFloat ms in
  Printf.sprintf "%04d-%s-%s %s:%s"
    (int_of_float (Js.Date.getFullYear d))
    (pad2 (int_of_float (Js.Date.getMonth d) + 1))
    (pad2 (int_of_float (Js.Date.getDate d)))
    (pad2 (int_of_float (Js.Date.getHours d)))
    (pad2 (int_of_float (Js.Date.getMinutes d)))

let fmt_cell_value (c : V.column) v =
  match v with
  | W.Int ms ->
      if c.V.c_type = "datetime" then fmt_date (float_of_int ms)
      else Wr.prop_text v
  | W.Int64 ms ->
      if c.V.c_type = "datetime" then fmt_date (Int64.to_float ms)
      else Wr.prop_text v
  | W.Date_ms ms -> fmt_date (Int64.to_float ms)
  | _ -> Wr.prop_text v

let cell_value blk (c : V.column) : W.t =
  match c.V.c_id with
  | "block/page" when is_page_row blk ->
      (* cljs page rows leave the Page column empty — LUI was showing
         the page's own title via a self block/page ref *)
      W.Nil
  | "block/title" | "block.temp/refs-count" | "block/created-at"
  | "block/updated-at" | "block/page" | "block/tags" ->
      Option.value (W.get blk c.V.c_id) ~default:W.Nil
  | id ->
      let value = match W.get blk id with
        | Some v -> v
        | None -> Option.value (Option.bind (W.get blk "block/properties")
            (fun props -> W.get props id)) ~default:W.Nil in
      match value with
      | W.String lang when id = "logseq.property.code/lang" ->
          W.String (Code_mirror.language_label lang)
      | _ -> value

(* ---------- cells ---------- *)

let project_pdf_rows (s : V.vstate) rows =
  if s.V.asset_class && not (V.Smap.is_empty s.V.pdf_annotations) then
    List.concat_map
      (fun uuid ->
         if V.Smap.mem uuid s.V.pdf_annotations then []
         else
           let children =
             if V.Sset.mem uuid s.V.pdf_expanded then
               Option.value ~default:[]
                 (V.Smap.find_opt uuid s.V.pdf_annotation_children)
             else []
           in
           uuid :: children)
      rows
  else rows

let all_row_uuids (s : V.vstate) =
  let rows, flat = match s.V.data with
  | Wr.VFlat { rows; _ } -> rows, true
  | Wr.VGrouped gs -> List.concat_map (fun g -> g.Wr.grows) gs, false
  | Wr.VGroupedList gs ->
      List.concat_map (fun g -> List.concat_map snd g.Wr.glparts) gs, false
  | Wr.VEmpty -> [], false
  in
  let rows = if flat then project_pdf_rows s rows else rows in
  let seen = ref V.Sset.empty in
  List.filter (fun uuid ->
      if V.Sset.mem uuid !seen then false
      else (seen := V.Sset.add uuid !seen; true)) rows

let selection_loading inst (s : V.vstate) = inst.V.kind = V.KAllPages && s.V.loading

let select_row ?rows inst ~uuid ~checked ~shift =
  let state = V.get inst in
  let visible = match rows with Some rows -> rows | None -> all_row_uuids state in
  let select rows =
    V.update inst (fun s ->
      V.table_select_row { s with V.table_action_pending = None } ~rows ~uuid ~checked ~shift) in
  match shift, rows, state.V.table_offset, state.V.table_anchor with
  | true, None, Some _, Some anchor when V.table_row_selected state anchor
      && not (List.mem anchor visible) ->
      let epoch = state.V.table_selection_epoch + 1 in
      V.update inst (fun s -> { s with V.table_selection_epoch = epoch; table_action_pending = Some epoch });
      let current () = (V.get inst).V.table_action_pending = Some epoch in
      (V.ops ()).V.o_full_action_rows inst (function
        | Ok data when current () -> select (all_row_uuids { state with V.data })
        | Error _ when current () ->
            V.update inst (fun s -> { s with V.table_action_pending = None });
            Toast.error (I.t "view/error")
        | _ -> ())
  | _ -> select visible

(* The selection target is 32 points; its centered 16-point chrome
   appears while hovered, focused or checked. *)
let checkbox_control inst ~id ~aria_label ~visible ~shown ~mixed ~on_toggle : t =
  Lui_elements.scoped (fun ctx ->
  let focused = Signal.state ctx.Lui_ui.ui_scheduler false in
  box ~on_focus_within:(Runtime.signal_set focused)
    [Ui_parts.float_prop L.Opacity
      ~value:(reactive (fun visible mixed focus -> if visible || mixed || focus then 1. else 0.)
        visible mixed (Signal.value focused))
    (Ui_components.with_props
       [Ui_components.Prop.hover_opacity 1.
       ;Ui_components.Prop.indicator_border_color "var(--lx-checkbox-border)"
       ;Ui_components.Prop.checked_indicator_border_color "hsl(var(--border))"]
      (Lui_elements.checkbox ~accessibility_identifier_signal:id ~label:aria_label
        ~width:32 ~height:32 ~gap:0 ~main:`center ~cross:`center
        ~border_color:"hsl(var(--primary))"
        ~disabled:(reactive (selection_loading inst) (sig_of inst))
        ~checked_signal:shown
        ~indeterminate_signal:mixed
        ~on_toggle_detail:(fun {checked; modifiers} ->
          on_toggle checked (modifiers land 2 <> 0))
        []))])

let checkbox_el ?(mixed = fun _ -> false) inst ~id ~aria_label ~shown ~on_toggle : t =
 Lui_elements.scoped (fun ctx ->
  let source = sig_of inst in
  (checkbox_control inst ~id:(Signal.constant ctx.ui_scheduler id) ~aria_label
    ~visible:(Logseq_el.own ctx (Signal.map shown source))
    ~shown:(Logseq_el.own ctx (Signal.map shown source))
    ~mixed:(Logseq_el.own ctx (Signal.map mixed source)) ~on_toggle))

let select_row_control ?hovered ?rows inst item : t =
 Lui_elements.scoped (fun ctx ->
  let id = Logseq_el.own ctx (Signal.map (fun (uuid, blk) ->
    let dbid = match W.map_get_int blk "db/id" with
      | Some n -> string_of_int n
      | None -> uuid in
    dbid ^ "-checkbox") item) in
  let shown = Logseq_el.own ctx (Signal.map2
    (fun (uuid, _) s -> V.table_row_selected s uuid) item (sig_of inst)) in
  let visible = match hovered with
    | Some hovered ->
        Logseq_el.own ctx (Signal.map2 (fun hovered selected -> hovered || selected) hovered shown)
    | None -> shown in
  checkbox_control inst ~id ~aria_label:(I.t "view.table/select-row")
      ~visible ~shown ~mixed:(Signal.constant ctx.ui_scheduler false)
      ~on_toggle:(fun checked shift ->
        select_row ?rows inst ~uuid:(fst (Signal.get item)) ~checked ~shift))

let select_cell ?hovered ?rows inst ~row_uuid ~blk : t =
 Lui_elements.scoped (fun ctx ->
  (select_row_control ?hovered ?rows inst (Signal.constant ctx.ui_scheduler (row_uuid, blk))))

let page_title_cell anchor =
  Ui_components.with_props
    [ Ui_components.Prop.white_space `nowrap
    ; Ui_components.Prop.overflow `hidden
    ; Ui_components.Prop.text_overflow `ellipsis ]
    anchor

(* Code is source text, even when it contains macro or link syntax. *)
let code_title block =
  Decode.prop_label block "logseq.property.node/display-type" = Some "code"

let code_caption value =
  String.split_on_char '\n' value |> List.map String.trim |> String.concat " "

let table_title ~uuid ~block value =
  let plain =
    if code_title block then Some (code_caption value) else Render_inline.plain_text value in
  match plain with
  | Some plain ->
      text ~white_space:`nowrap ~overflow:`hidden ~text_overflow:`ellipsis
        ~grow:1. ~value:plain []
  | None ->
      paragraph ~as_:`Span ~truncate:true ~grow:1.
        (Render_inline.parse ~self:uuid ~table:true value)

let pdf_annotation_title ?title annotation =
  let title =
    match title with
    | Some title -> title
    | None -> Option.value ~default:"" (W.map_get_string annotation "block/title")
  in
  let title =
    if String.trim title <> "" && title <> "pdf area highlight" then title
    else I.t "asset/pdf-area-highlight-title"
  in
  let page =
    match W.map_get_int annotation "logseq.property.pdf/hl-page" with
    | Some page -> string_of_int page
    | None -> "?"
  in
  "P" ^ page ^ {js| · |js} ^ title

let pdf_row_children (s : V.vstate) uuid =
  Option.value ~default:[] (V.Smap.find_opt uuid s.V.pdf_annotation_children)

let block_title_cell inst item (c : V.column) : t =
  Lui_elements.scoped (fun context ->
  let hovered = Signal.state context.Lui_ui.ui_scheduler false in
  let focused = Signal.state context.Lui_ui.ui_scheduler false in
  let anchor (uuid, _) = Printf.sprintf "table-title-%d-%s" inst.V.id uuid in
  let caption (_, blk) = Wr.prop_text (cell_value blk c) in
  let uuid () = fst (Signal.get item) in
  let hover on = Signal.set hovered on; Runtime.flush () in
  let ghost icon_name title_ on_press =
    Ui_components.icon_button ~variant:`ghost ~size:`icon ~icon:(Icons.name_ref icon_name)
      ~width:24 ~height:24 ~padding:4
      ~foreground:"muted-foreground"
      ~background:"var(--lx-gray-01, var(--ls-primary-background-color, var(--rx-gray-01)))"
      ~label:title_ ~on_press:(fun _ -> on_press ()) []
  in
  let edit _ =
    let ((row_uuid, blk) as current) = Signal.get item in
    let annotation =
      if (V.get inst).V.asset_class then
        V.Smap.find_opt row_uuid (V.get inst).V.pdf_annotations
      else None
    in
    let block, title =
      match annotation with
      | Some entity ->
          let block = Decode.block_of_wire entity in
          let title = block.Model.block_title in
          { block with Model.block_uuid =
              (match block.Model.block_uuid with Some _ -> block.Model.block_uuid | None -> Some row_uuid) },
          title
      | None ->
          let block = Decode.block_of_wire blk in
          (* Use the displayed caption for the initial caret position. *)
          let title = caption current in
          { block with Model.block_uuid = Some row_uuid
          ; block_title = if title <> "" then title else block.Model.block_title },
          title
    in
    Table_title_editor.show ~anchor:(anchor current) ~column_width:(column_width (V.get inst) c)
      { block with Model.block_title = title }
  in
  let pdf_sig =
    Logseq_el.own context
      (Signal.cutoff
         (fun (a : V.vstate) (b : V.vstate) ->
           a.V.pdf_annotations == b.V.pdf_annotations
           && a.V.pdf_annotation_children == b.V.pdf_annotation_children
           && V.Sset.equal a.V.pdf_expanded b.V.pdf_expanded)
         (sig_of inst))
  in
  let content =
    reactive (fun pdf_state ((row_uuid, block) as current) ->
      Lui_elements.scoped (fun ctx ->
        let title = Editor_state.title_signal ctx (Some row_uuid) (caption current) in
        let base =
          if (V.get inst).V.asset_class then
            text ~white_space:`nowrap ~overflow:`hidden ~text_overflow:`ellipsis
              ~value:(reactive Fun.id title) []
          else reactive (table_title ~uuid:row_uuid ~block) title
        in
        match V.Smap.find_opt row_uuid pdf_state.V.pdf_annotations with
        | None -> base
        | Some annotation ->
            let open_annotation () =
              Pdf_assets.open_block_ref (Decode.block_of_wire annotation)
            in
            let annotation_uuid =
              Option.value ~default:row_uuid
                (W.map_get_uuid annotation "block/uuid")
            in
            let raw_title =
              Option.value ~default:"" (W.map_get_string annotation "block/title")
            in
            let annotation_title =
              Editor_state.title_signal ctx (Some annotation_uuid) raw_title
            in
            row ~grow:1. ~min_width:0 ~height:32 ~cross:`center ~margin_left:24
              [ Ui_components.button ~variant:`ghost ~size:`sm ~height:24
                  ~padding_horizontal:4 ~min_width:0 ~main:`start
                  ~text:""
                  ~label:(I.t "asset/open-pdf-annotation")
                  ~tooltip:(I.t "asset/open-pdf-annotation")
                  ~foreground:Ui_theme.Semantic.text_secondary
                  ~on_press:(fun _ -> open_annotation ())
                  [ text ~grow:1. ~min_width:0 ~white_space:`nowrap ~overflow:`hidden
                      ~text_overflow:`ellipsis
                      ~value:(reactive (fun title -> pdf_annotation_title ~title annotation)
                         annotation_title)
                      [] ]
              ; row ~width:16 ~min_width:16 ~height:24 [] ] ))
      pdf_sig item
  in
  let expansion_control =
    reactive
      (fun pdf_state (row_uuid, blk) ->
         let ext = Option.value ~default:"" (W.map_get_string blk "logseq.property.asset/type") in
         let children = pdf_row_children pdf_state row_uuid in
         if ext = "pdf" && children <> [] then
           let expanded = V.Sset.mem row_uuid pdf_state.V.pdf_expanded in
           let label =
             I.t
               (if expanded then "asset/collapse-pdf-annotations"
                else "asset/expand-pdf-annotations")
           in
           Ui_components.icon_button ~variant:`ghost ~size:`icon
             ~icon:(`app
                (if expanded then "rotating-arrow-down" else "rotating-arrow"))
             ~width:24 ~height:24 ~padding:4
             ~foreground:Ui_theme.Semantic.text_muted
             ~label ~tooltip:label
             ~on_press:(fun _ ->
               V.update inst (fun s ->
                 { s with V.pdf_expanded =
                     if V.Sset.mem row_uuid s.V.pdf_expanded then
                       V.Sset.remove row_uuid s.V.pdf_expanded
                     else V.Sset.add row_uuid s.V.pdf_expanded }))
             []
         else Logseq_el.nothing)
      pdf_sig item
  in
  (* Native dispatches to the deepest press target. Web button clicks
     bubble, so only the caption should handle editing there. *)
  let press = Ui_parts.pressable ~on_press:edit in
  let bind_edit, caption_view =
    if Platform.desktop then press, content
    else Fun.id, Ui_parts.int_prop L.PaddingRight
      ~value:(reactive (fun hover focus -> if hover || focus then 48 else 0)
        (Signal.value hovered) (Signal.value focused))
      (press (row ~grow:1. ~min_width:0 ~height:32 ~cross:`center
                ~data_attrs:["data-table-edit", "true"] [content])) in
  let ghost_actions =
    reactive
      (fun pdf_state (row_uuid, _) ->
         if V.Smap.mem row_uuid pdf_state.V.pdf_annotations then Logseq_el.nothing
         else
           Ui_parts.float_prop L.Opacity
             ~value:(reactive (fun hover focus -> if hover || focus then 1. else 0.)
               (Signal.value hovered) (Signal.value focused))
             (Ui_components.with_props
               [Ui_components.Prop.position `absolute;Ui_components.Prop.inset_right (-4.);
                Ui_components.Prop.inset_top 4.]
               (row ~cross:`center ~gap:0 ~height:24 ~style_class:"ls-title-ghosts"
                  ~transition:"opacity 100ms cubic-bezier(0.4, 0, 1, 1)"
                  [ ghost "arrow-right" (I.t "ui/open") (fun () ->
                      Runtime.mark_nav ();
                      Platform.set_location_hash
                        ("#/page/" ^ Ui_services.uri_encode_component (uuid ())))
                  ; ghost "layout-columns" (I.t "ui/open-as-split")
                      (fun () -> Layout_state.open_beside (uuid ())) ])))
      pdf_sig item
  in
  Ui_components.with_props
    [Ui_components.Prop.position `relative;Ui_components.Prop.overflow `hidden]
    (bind_edit @@ row ~cross:`center ~grow:1. ~min_width:0 ~height:32 ~max_height:32
       ~on_pointer_enter:(fun _ -> hover true)
       ~on_pointer_leave:(fun _ -> hover false)
       ~accessibility_identifier:(reactive anchor item)
       ~on_focus_within:(Runtime.signal_set focused)
       ~style_class:"table-block-title"
       [ expansion_control
       ; caption_view
       ; ghost_actions
       ]))

let title_cell inst ~row_uuid ~blk (c : V.column) : t =
  let title = Wr.prop_text (cell_value blk c) in
  match inst.V.kind, W.get blk "block/name" with
  | V.KAllPages, Some (W.String name) ->
      (* cljs page-title-cell: a.page-ref.truncate — a real anchor so
         the delegated a.page-ref click/hover/context-menu readers pick
         it up; href prefers block/uuid via data-uuid *)
      let page_name =
        if row_uuid <> "" then row_uuid
        else if name <> "" then name
        else title
      in
      page_title_cell
        (Lui_elements.scoped (fun ctx ->
          link ~min_width:0 ~style_class:"page-ref"
          ~url:(Runtime.nav_hash ("#/page/" ^ Ui_services.uri_encode_component page_name))
          ~target:`self_
          ~text:(reactive Fun.id (Editor_state.title_signal ctx (Some row_uuid) title))
          ~data_attrs:
            ([ ("data-ref", String.lowercase_ascii page_name)
             ; ("data-tooltip", title); ("draggable", "true") ]
             @ if row_uuid <> "" then [ ("data-uuid", row_uuid) ]
               else [])
          []))
  | _ ->
      Lui_elements.scoped (fun ctx ->
        block_title_cell inst (Signal.constant ctx.ui_scheduler (row_uuid, blk)) c)

let visible_multi_values (c : V.column) xs =
  List.filter
    (fun x ->
      if c.V.c_id = "block/tags" then
        Option.exists ((<>) "") (Wr.ref_title x)
        && Wr.ident_of_value x <> Some "logseq.class/Page"
      else Wr.prop_text x <> "")
    xs

let datetime_parts ms =
  let date = Dates.fields ms in
  let title = Dates.journal_title_ymd ~y:date.year ~m:date.month ~d:date.day in
  let url = "#/page/" ^ Ui_services.uri_encode_component title in
  let date_text = Printf.sprintf "%04d-%02d-%02d" date.year date.month date.day in
  let time_text = Printf.sprintf "%02d:%02d" date.hours date.minutes in
  url, date_text, time_text

let datetime_ms_of blk (c : V.column) =
  match cell_value blk c with
  | W.Int ms -> Some (float_of_int ms)
  | W.Int64 ms | W.Date_ms ms -> Some (Int64.to_float ms)
  | _ -> None

let datetime_cell ?bind_toggle ms =
  let url, date_text, time_text = datetime_parts ms in
  let activate () =
    Runtime.mark_nav ();
    Ui_services.nav_set_hash (Runtime.nav_hash url) in
  Lui_elements.scoped (fun context ->
    Option.iter (fun bind -> bind context.ui_scope activate) bind_toggle;
    row ~gap:4 ~cross:`center ~min_width:0
    [ Properties_value.table_date_link @@
      link ~style_class:"page-ref table-date-link" ~url ~target:`self_ ~text:date_text
        ~data_attrs:["tabindex", "-1"]
        ~on_press:(fun _ -> activate ()) []
    ; text ~value:time_text ~white_space:`nowrap ~overflow:`hidden
        ~text_overflow:`ellipsis [] ])

let recycled_datetime_cell ~bind_toggle item (c : V.column) =
  Lui_elements.scoped (fun context ->
    let parts =
      Lui_ui.map context (fun (_, blk) ->
        Option.map datetime_parts (datetime_ms_of blk c)) item
    in
    let activate () =
      match Signal.get parts with
      | Some (url, _, _) ->
          Runtime.mark_nav ();
          Ui_services.nav_set_hash (Runtime.nav_hash url)
      | None -> ()
    in
    bind_toggle context.ui_scope activate;
    if_ ~test:(reactive Option.is_some parts)
      (row ~gap:4 ~cross:`center ~min_width:0
         [ Properties_value.table_date_link @@
           link ~style_class:"page-ref table-date-link"
             ~url:(reactive (function Some (u, _, _) -> u | None -> "") parts)
             ~target:`self_
             ~text:(reactive (function Some (_, d, _) -> d | None -> "") parts)
             ~data_attrs:["tabindex", "-1"]
             ~on_press:(fun _ -> activate ()) []
         ; text
             ~value:(reactive (function Some (_, _, t) -> t | None -> "") parts)
             ~white_space:`nowrap ~overflow:`hidden ~text_overflow:`ellipsis [] ]))

let table_ref_link =
  Ui_components.with_props
    [ Ui_components.Prop.position `relative
    ; Ui_components.Prop.hover_foreground Ui_theme.Semantic.text_link ]

let recycled_ref_cell item (c : V.column) =
  Lui_elements.scoped (fun context ->
    let ref_info =
      Lui_ui.map context (fun (_, blk) ->
        match cell_value blk c with
        | W.Map _ as v when Wr.ref_uuid v <> None ->
            let t_ = Option.value (Wr.ref_title v) ~default:"" in
            let href = Option.value (Wr.ref_uuid v) ~default:t_ in
            Some (t_, href)
        | _ -> None) item
    in
    if_ ~test:(reactive Option.is_some ref_info)
      (table_ref_link
         (link ~style_class:"page-ref"
            ~text:(reactive (function Some (t_, _) -> t_ | None -> "") ref_info)
            ~foreground:"var(--lx-gray-11, var(--ls-secondary-text-color))"
            ~data_attrs:(reactive (function
              | Some (t_, href) ->
                  [ ("data-uuid", href); ("tabindex", "0")
                  ; ("draggable", "true")
                  ; ("data-ref", String.lowercase_ascii t_) ]
              | None -> []) ref_info)
            [])))

let prop_cell ?bind_toggle ~blk (c : V.column) : t =
  match cell_value blk c with
  | W.Int ms when c.c_type = "datetime" && not (Ui_services.env_publishing ()) -> datetime_cell ?bind_toggle (float_of_int ms)
  | (W.Int64 ms | W.Date_ms ms) when c.c_type = "datetime" && not (Ui_services.env_publishing ()) -> datetime_cell ?bind_toggle (Int64.to_float ms)
  | W.Map _ as v when Wr.ref_uuid v <> None ->
      let t_ = Option.value (Wr.ref_title v) ~default:"" in
      let href = Option.value (Wr.ref_uuid v) ~default:t_ in
      table_ref_link
        (link ~style_class:"page-ref" ~text:t_ ~foreground:"var(--lx-gray-11, var(--ls-secondary-text-color))"
           ~data_attrs:
             [ ("data-uuid", href); ("tabindex", "0")
             ; ("draggable", "true")
             ; ("data-ref", String.lowercase_ascii t_) ]
           [])
  | W.Array xs when c.V.c_many ->
      (* cljs pv: .property-value-inner > .multi-values > select-items;
         the implicit Page class is hidden *)
      let items = visible_multi_values c xs in
      let item_els =
        List.map
          (fun x ->
            let t_ = Wr.prop_text x in
            if c.V.c_id = "block/tags" then
              (* cljs select-item -> page-cp {:tag?}:
                 .block-tag[data-tag-uuid] chip wrapping
                 a.relative.tag[data-ref][data-uuid][draggable] — the
                 delegated context menu reads the chip attrs, click
                 readers the anchor's attrs. *)
              (let tuuid =
                   Option.value (Wr.ref_uuid x) ~default:""
                 in
                 row ~cross:`center
                   ~style_class:"select-item block-tag"
                   ~data_attrs:
                     ([ ("data-tag-title", t_) ]
                      @ if tuuid <> "" then [ ("data-tag-uuid", tuuid) ]
                        else [])
                   [ Ui_components.chrome_button ~hover_foreground:Ui_components.tag_link_foreground
                       (Ui_components.with_props
                       [ Ui_components.Prop.position `relative ]
                       (link ~style_class:"tag" ~text:("#" ^ t_)
                       ~data_attrs:
                         ([ ("tabindex", "0"); ("draggable", "true")
                          ; ("data-ref", String.lowercase_ascii t_) ]
                          @ if tuuid <> ""
                            then [ ("data-uuid", tuuid) ]
                            else [])
                       [])) ])
            else
              box
                    [ table_ref_link
                        (link ~style_class:"page-ref" ~text:t_ ~foreground:"var(--lx-gray-11, var(--ls-secondary-text-color))"
                        ~data_attrs:
                          ([ ("tabindex", "0"); ("draggable", "true")
                           ; ("data-ref", String.lowercase_ascii t_) ]
                           @ (match Wr.ref_uuid x with
                              | Some u -> [ ("data-uuid", u) ]
                              | None -> []))
                        []) ])
          items
      in
      box ~style_class:"property-value-inner" ~min_width:0
        [ Ui_components.with_props
            [ Ui_components.Prop.cursor `pointer ]
            (row ~cross:`center ~grow:1. ~gap:4 ~min_width:0
               ~style_class:"multi-values"
               (Properties_value.table_ref_values item_els)) ]
  | W.Bool b when c.V.c_type = "checkbox" ->
      Ui_components.checkbox ~checked:b ~border_color:"hsl(var(--muted-foreground))" ~disabled:true []
  | v ->
      text ~value:(fmt_cell_value c v) ~white_space:`nowrap
        ~overflow:`hidden ~text_overflow:`ellipsis []

let cell_id inst ~group_key row_uuid column =
  let group = match group_key with Some key -> key ^ "-" | None -> "" in
  Printf.sprintf "table-%d-cell-%s%s-%s" inst.V.id group row_uuid column

let focus_cell inst ~group_key row_uuid (column : V.column) =
  V.update inst (fun s ->
    { s with V.table_cell_focus = Some (group_key, row_uuid, column.V.c_id) });
  Option.iter (fun (cell : Ui_services.el) ->
    if not (is_pinned (V.get inst) column) then
      Ui_services.dom_scroll_table_cell_into_view cell;
    cell.focus ())
    (Ui_services.dom_by_id (cell_id inst ~group_key row_uuid column.V.c_id))

let neighbor ~backward is_current items =
  let rec next = function
    | item :: after :: _ when is_current item -> Some after
    | _ :: rest -> next rest
    | [] -> None in
  next (if backward then List.rev items else items)

let table_cell_navigation ?activate ?edit inst ~group_key ~row_uuid ~rows ~column {key; _} =
  match key with
  | " " | "Spacebar" ->
      Option.iter (fun activate -> activate ()) activate
  | "ArrowLeft" | "ArrowRight" ->
      let state = V.get inst in
      let cells = List.filter (fun c -> c.V.c_id <> "select") (visible_columns state) in
      let pinned, free = List.partition (is_pinned state) cells in
      let backward = key = "ArrowLeft" in
      let ordered = if backward then List.rev (pinned @ free) else pinned @ free in
      (match neighbor ~backward:false (fun c -> c.V.c_id = column.V.c_id) ordered with
       | Some next -> focus_cell inst ~group_key row_uuid next
       | None ->
           match ordered, neighbor ~backward (String.equal row_uuid) (rows ()) with
           | first :: _, Some uuid -> focus_cell inst ~group_key uuid first
           | _ -> ())
  | "ArrowUp" | "ArrowDown" ->
      Option.iter (fun uuid -> focus_cell inst ~group_key uuid column)
        (neighbor ~backward:(key = "ArrowUp") (String.equal row_uuid) (rows ()))
  | "Enter" ->
      (match edit with
       | Some start -> start ()
       | None ->
           Layout_state.open_beside row_uuid;
           V.update inst V.table_clear_selection)
  | "Escape" ->
      V.update inst (fun s -> { s with V.table_cell_focus = None });
      Option.iter (fun (row : Ui_services.el) -> row.focus ())
        (Option.bind (Ui_services.dom_by_id (cell_id inst ~group_key row_uuid column.V.c_id))
           (fun cell -> cell.Ui_services.closest ".ls-table-row"))
  | _ -> ()

let file_label ~row_uuid ~ext blk =
  let title = Option.value (W.map_get_string blk "block/title") ~default:"" in
  Wr.asset_file_label ~title ~uuid:row_uuid ~ext

let file_cell ?bind_edit ?bind_toggle inst c ~row_uuid blk =
  let ext = Option.value (W.map_get_string blk "logseq.property.asset/type") ~default:"" in
  if Asset_dom.is_image ext then
    reactive ~equal:(fun a b -> column_width a c = column_width b c)
      (fun s -> Asset_dom.gallery_cover ~width:(max 1 (column_width s c - 1)) ~height:30 blk)
      (sig_of inst)
  else
    let label = file_label ~row_uuid ~ext blk in
    let open_file = Asset_dom.open_table_file ~uuid:row_uuid ~ext ~label in
    let activate () = open_file ~shift:false ~new_window:false blk in
    Lui_elements.scoped (fun ctx ->
      Option.iter (fun bind -> bind ctx.ui_scope activate) bind_edit;
      Option.iter (fun bind -> bind ctx.ui_scope activate) bind_toggle;
      inner_cell [text ~value:label ~white_space:`nowrap ~overflow:`hidden ~text_overflow:`ellipsis
        ~foreground:Ui_theme.Semantic.text_link
        ~on_press_detail:(fun detail ->
          if detail.button = 0 then
            let modifier = if Ui_services.env_is_mac () then 4 else 1 in
            open_file ~shift:(detail.modifiers land 2 <> 0) ~new_window:(detail.modifiers land modifier <> 0) blk) []])

let refresh_cell inst row_uuid =
  let view_uuid = (V.get inst).V.view_uuid and repo = Runtime.repo () in
  fun () ->
    if Runtime.repo () = repo && (V.get inst).V.view_uuid = view_uuid
       && !(inst.V.pending_selection) = None then begin
      V.update inst (fun s -> V.pin_edited_row s row_uuid);
      refresh inst
    end

(* The compact projection omits counts above Render_snapshot.block_refs_count_scan_limit.
   Only an explicit request for the exact count should pay for an unbounded scan. *)
let backlink_count inst uuid =
  Lui_elements.scoped (fun ctx ->
    let count = Signal.state ctx.Lui_ui.ui_scheduler None in
    let current = V.current_view inst in
    let live () = Ui_effect.alive ctx.ui_scope && current () in
    let fail () = if live () then Toast.error (I.t "view/error") in
    let load () =
      Views_db.snapshots [Views_db.resource_ref_count uuid] ~on_error:fail ~f:(fun snap ->
        if live () then match Views_db.snapshot_value snap (Views_db.key_ref_count uuid) with
          | Some (W.Int n) -> Runtime.signal_set count (Some n)
          | _ -> fail ()) in
    reactive (function
      | Some n -> text ~value:(string_of_int n) []
      | None -> Ui_components.button ~variant:`ghost ~size:`sm
          ~text:(I.t1 "view.table/backlink-count-over-limit" "500")
          ~label:(I.t "view.table/show-backlink-count") ~padding_horizontal:0 ~on_press:load [])
      (Signal.value count))

let property_cell inst ~row_uuid ~blk (c : V.column) p value =
  let row =
    W.Map
      [ (W.Keyword "property", p)
      ; (W.Keyword "property-id", W.Keyword c.V.c_id)
      ; (W.Keyword "value", value)
      ; ( W.Keyword "block.temp/owner-repeated?"
        , W.Bool (Properties_data.getb blk "logseq.property.repeat/repeated?") ) ]
  in
  let pctx : Properties_value.ctx =
    { owner_key = "view-" ^ string_of_int inst.V.id
    ; navigation_owner = Property_navigation.owner
        ~scope:("view-" ^ string_of_int inst.V.id) ~container:row_uuid
    ; block_uuid = row_uuid
    ; block_id = Properties_data.entity_id_of blk
    ; refresh = refresh_cell inst row_uuid
    ; is_page = is_page_row blk
    ; class_schema = false }
  in
  pctx, row

let recycled_tags_cell inst item (c : V.column) =
  let property =
    W.Map
      [ (W.Keyword "db/ident", W.Keyword c.V.c_id)
      ; (W.Keyword "logseq.property/type", W.Keyword "class")
      ; (W.Keyword "db/cardinality", W.Keyword "db.cardinality/many")
      ; (W.Keyword "block/title", W.String c.V.c_name)
      ]
  in
  Lui_elements.scoped (fun context ->
    let has_array =
      Lui_ui.map context (fun (_, blk) ->
        match cell_value blk c with W.Array _ -> true | _ -> false) item
    in
    if_ ~test:has_array
      (let cell_sig =
         Lui_ui.map context (fun (row_uuid, blk) ->
           let values = match cell_value blk c with
             | W.Array xs -> visible_multi_values c xs
             | _ -> []
           in
           property_cell inst ~row_uuid ~blk c property (W.Array values)) item
       in
       Properties_value.recycled_tag_cell cell_sig))

let cell_content ?bind_edit ?bind_toggle inst ~row_uuid ~blk (c : V.column) : t =
  match c.V.c_id with
       | "select" -> select_cell inst ~row_uuid ~blk
       | "block/title" -> title_cell inst ~row_uuid ~blk c
       | "file" -> file_cell ?bind_edit ?bind_toggle inst c ~row_uuid blk
       | "block.temp/refs-count" when inst.V.kind = V.KAllPages
           && W.get blk c.V.c_id = Some W.Nil -> backlink_count inst row_uuid
       | _ -> (
           match c.V.c_prop with
           | Some p ->
               (* cljs table cells are inline value editors — reuse the
                  property-panel cell on a row synthesized from the
                  column's property entity + this row's value *)
               let pctx, row = property_cell inst ~row_uuid ~blk c p (cell_value blk c) in
               let value = Properties_value.view ?bind_edit ?bind_toggle ~table_view:true ~compact:true ~hover:None pctx row in
               (* Read-only inline fragments need a parent even in a recycled cell. *)
               if Properties_value.read_only_in_table p then inner_cell [value] else value
           | None -> (
               match cell_value blk c with
               | W.Array xs
                 when c.V.c_id = "block/tags" && c.V.c_many
                      && not (Ui_services.env_publishing ()) ->
                   let values = visible_multi_values c xs in
                   let property =
                     W.Map
                       [ (W.Keyword "db/ident", W.Keyword c.V.c_id)
                       ; (W.Keyword "logseq.property/type", W.Keyword "class")
                       ; (W.Keyword "db/cardinality", W.Keyword "db.cardinality/many")
                       ; (W.Keyword "block/title", W.String c.V.c_name)
                       ]
                   in
                   let pctx, value_row = property_cell inst ~row_uuid ~blk c property (W.Array values) in
                   Properties_value.node_view ~positioned:false ~register_control:false
                     ~surface:`Tag_cell pctx value_row
               | _ -> prop_cell ?bind_toggle ~blk c))

(* The focus and navigation target also owns the content padding.
   File previews use the entire width up to the one-pixel separator. *)
let cell_props =
  let open Ui_components.Prop in
  let clipped = [overflow `hidden] in
  let select = cursor `pointer :: clipped in
  let bordered =
    shadow "inset -1px 0 0 hsl(var(--border))"
    :: focus_shadow "inset 0 0 0 2px hsl(var(--ring))" :: clipped in
  let full_width = padding_right 1 :: bordered in
  let value = padding_left 8 :: padding_right 9 :: bordered in
  fun (c : V.column) -> match c.c_id with
    | "select" -> select
    | "file" -> full_width
    | "block/title" -> value
    | _ when Option.exists Properties_value.read_only_in_table c.c_prop -> full_width
    | _ -> value

let row_selection ctx inst item =
  Lui_ui.map2 ctx (fun (uuid, _) state -> V.table_row_selected state uuid) item (sig_of inst)

(* Property cells accept arrow navigation even when they are outside
   the tab order. Share their encoded attributes across the row. *)
let cell_attributes =
  let active = L.data_attrs_encode ["tabindex", "0"; "data-table-keyboard-nav", "true"] in
  let inactive = L.data_attrs_encode ["tabindex", "-1"; "data-table-keyboard-nav", "true"] in
  fun ctx selected -> Lui_ui.map ctx (fun on -> if on then active else inactive) selected

let item_cell ?shown ?in_row ?(rows = fun () -> []) ~reuse ~group_key inst item (c : V.column) : t =
 Lui_elements.scoped (fun ctx ->
  let editor = ref None and toggle = ref None in
  let bind action scope start =
    action := Some start;
    Signal.on_dispose scope (fun () ->
      match !action with Some active when active == start -> action := None | _ -> ())
  in
  let content_of (row_uuid, blk) =
    cell_content ~bind_edit:(bind editor) ~bind_toggle:(bind toggle) inst ~row_uuid ~blk c in
  let content =
    if not reuse then content_of (Signal.get item)
    else match c.V.c_id with
      | "select" -> select_row_control inst item
      | "block/title" when inst.V.kind = V.KAllPages ->
          reactive (fun (row_uuid, blk) -> title_cell inst ~row_uuid ~blk c) item
      | "block/title" -> block_title_cell inst item c
      | "block.temp/refs-count" when inst.V.kind = V.KAllPages -> reactive content_of item
      | "block.temp/refs-count"
        when c.V.c_prop = None ->
          text ~value:(reactive (fun (_, blk) ->
            fmt_cell_value c (cell_value blk c)) item)
            ~white_space:`nowrap ~overflow:`hidden ~text_overflow:`ellipsis []
      | _ when c.V.c_prop = None && c.V.c_type = "datetime"
               && not (Ui_services.env_publishing ()) ->
          recycled_datetime_cell ~bind_toggle:(bind toggle) item c
      | "block/page" when c.V.c_prop = None && not c.V.c_many ->
          recycled_ref_cell item c
      | "block/tags"
        when c.V.c_prop = None && c.V.c_many
             && not (Ui_services.env_publishing ()) ->
          recycled_tags_cell inst item c
      | _ -> reactive content_of item in
  let content = match shown with
    | None -> content
    | Some visible -> if_ ~test:visible content in
  (* The row supplies a 32-point content band to both pinned and free
     cells. Standalone cells need their own height and selection scope. *)
  let size, height, attrs = match in_row with
    | Some (width_signal, attrs) ->
        bind_column_layout inst c ~width_signal, None, attrs
    | None -> with_column_width inst c, Some 32, cell_attributes ctx (row_selection ctx inst item) in
  let select = c.V.c_id = "select" in
  let data_attrs =
    if select then Some ["tabindex", "-1"; "data-table-row-select", "true"]
    else if c.V.c_id = "block/title" then
      (* The page link owns the tab stop. Arrow keys can still focus its cell. *)
      let tab = if inst.V.kind = V.KAllPages && not Platform.desktop then "-1" else "0" in
      Some ["tabindex", tab; "data-table-keyboard-nav", "true"]
    else None in
  (* A save can move a row between groups. Keep the logical cell while
     the old and new groups exchange their mounted rows. *)
  let on_focus_within focused =
    let target = Some (group_key, fst (Signal.get item), c.V.c_id) in
    let current = (V.get inst).V.table_cell_focus in
    if focused <> (current = target) then
      V.update inst (fun s -> {s with V.table_cell_focus = if focused then target else None}) in
  let on_appear =
    match (V.get inst).V.table_cell_focus with
    | Some (_, uuid, ident) when ident = c.c_id && fst (Signal.get item) = uuid ->
        Some (fun () ->
          match Ui_services.dom_active_element () with
          | Some active when active.tag () = "BODY" -> focus_cell inst ~group_key uuid c
          | _ -> ())
    | _ -> None in
  let cell =
    row ~on_focus_within ?on_appear ?height ~cross:(if c.V.c_id = "file" then `start else `center)
      ~accessibility_identifier:(reactive (fun (uuid, _) ->
        cell_id inst ~group_key uuid c.V.c_id) item)
      ?data_attrs
      ~on_navigation_key:(fun event ->
        table_cell_navigation ?activate:!toggle ?edit:!editor inst ~group_key ~row_uuid:(fst (Signal.get item))
          ~rows ~column:c event)
      [ content ] in
  let cell = if Option.is_some data_attrs then cell else Ui_parts.string_prop L.DataAttrs ~value_signal:attrs cell in
  (* Native paints keyboard focus from the typed focus shadow. Only the
     web cell needs the DOM class that tracks the navigation target. *)
  let cell =
    if Platform.desktop then cell
    else if select then Ui_parts.string_prop L.StyleClass ~value:"ls-table-cell" cell
    else Ui_parts.string_prop L.StyleClass
      ~value:(reactive (fun (uuid, _) state ->
        if state.V.table_cell_focus = Some (group_key, uuid, c.V.c_id)
        then "ls-table-cell selected" else "ls-table-cell") item (sig_of inst)) cell in
  size (Ui_components.with_props (cell_props c) cell))

(* ---------- header ---------- *)

let selected_row_uuids (s : V.vstate) =
  List.filter (V.table_row_selected s) (all_row_uuids s)

let selected_row_count (s : V.vstate) =
  match s.V.table_offset, s.V.table_select_all, s.V.data with
  | Some _, true, Wr.VFlat { count; _ } -> max 0 (count - V.Sset.cardinal s.V.table_excluded)
  | Some _, false, _ -> V.Sset.cardinal s.V.selected
  | None, true, Wr.VFlat { count; _ } ->
      max 0 (count - List.length (List.filter
        (fun uuid -> V.Sset.mem uuid s.V.table_excluded) (all_row_uuids s)))
  | _ -> List.length (selected_row_uuids s)

let selected_uuids inst = selected_row_uuids (V.get inst)

let sortable c =
  not
    (List.mem c.V.c_id
       [ "select"; "id"; "block/page" ])

let header_select_cell ?rows ?(id = "header-checkbox") inst : t =
  let counts (s : V.vstate) =
    match rows, s.V.data with
    | None, Wr.VFlat { count; _ } -> selected_row_count s, count
    | _ ->
        let uuids = match rows with Some rows -> rows | None -> all_row_uuids s in
        List.length (List.filter (V.table_row_selected s) uuids), List.length uuids in
  let shown s = let selected, total = counts s in selected > 0 && selected = total in
  let mixed s = let selected, total = counts s in selected > 0 && selected < total in
  row ~cross:`center ~main:`center ~width:32 ~height:32
    [ checkbox_el ~mixed inst ~id ~shown
        ~aria_label:(I.t "view.table/select-all")
        ~on_toggle:(fun on _shift ->
          V.update inst (fun s ->
            match rows with
            | None -> V.table_select_all_rows s on
            | Some rows -> V.table_set_rows s ~rows ~checked:on)) ]

let set_column_sort inst (c : V.column) asc =
  V.update inst (fun s ->
      let sorting =
        if List.exists (fun so -> so.V.s_id = c.V.c_id) s.V.sorting then
          List.map
            (fun so ->
              if so.V.s_id = c.V.c_id then { so with V.s_asc = asc } else so)
            s.V.sorting
        else { V.s_id = c.V.c_id; s_asc = asc } :: s.V.sorting
      in
      { s with V.sorting = sorting });
  V.persist_sorting inst;
  refresh inst

let header_controls inst (c : V.column) ~dragged ~menu : t =
  let glyph = Icons.name_ref (match c.c_id with
    | "block/title" -> "typography"
    | "block/page" -> "file"
    | "block/created-at" | "block/updated-at" -> "calendar"
    | "file" -> "photo"
    | "block/tags" -> "hash"
    | _ -> Option.value (Properties_data.value_type_icon c.c_type)
        ~default:"align-left") in
  let sort (s : V.vstate) =
    List.find_opt (fun x -> x.V.s_id = c.c_id) s.sorting in
  let reverse () =
    if not (dragged ()) then
      Option.iter (fun x -> set_column_sort inst c (not x.V.s_asc)) (sort (V.get inst)) in
  let ascending s = Option.exists (fun x -> x.V.s_asc) (sort s) in
  row ~grow:1. ~min_width:0 ~cross:`center
    [ Ui_components.button ~text:"" ~variant:`ghost ~size:`sm ~label:c.c_name
        ~foreground:"var(--lx-gray-12, var(--ls-secondary-text-color))"
        ~main:`start ~height:32 ~padding_horizontal:8 ~gap:5 ~grow:1. ~min_width:0
        ~on_press:(fun () -> if not (dragged ()) then menu ())
        [ icon ~name:glyph ~point_size:14 ~foreground:"hsl(var(--muted-foreground))" []
        ; text ~value:c.c_name ~white_space:`nowrap ~min_width:0
            ~overflow:`hidden ~text_overflow:`ellipsis [] ]
    ; if_ ~test:(reactive (fun s -> Option.is_some (sort s)) (sig_of inst))
        (Ui_components.button ~text:"" ~variant:`ghost ~size:`sm
           ~label:(I.t1 "view.table/reverse-sort" c.c_name)
           ~tooltip:(reactive (fun s -> I.t (if ascending s then "view.table/sort-descending"
             else "view.table/sort-ascending")) (sig_of inst))
           ~foreground:"var(--lx-gray-12, var(--ls-secondary-text-color))" ~width:24 ~min_width:24 ~height:24 ~min_height:24
           ~padding:0 ~margin_right:4 ~on_press:reverse
           [ icon ~point_size:15 ~name:(reactive (fun s ->
               Icons.name_ref (if ascending s then "arrow-up" else "arrow-down")) (sig_of inst)) [] ]) ]

let sort_menu_items inst (c : V.column) =
  [ P.MItem ((I.t "view.table/sort-ascending"), fun () -> set_column_sort inst c true)
  ; P.MItem ((I.t "view.table/sort-descending"), fun () -> set_column_sort inst c false) ]

(* sort options as dropdown menuitems — cljs prepends them as
   more-options before the property configure list, with arrow icons *)
let sort_menuitem_els inst (c : V.column) =
  List.map
    (fun (label, asc) ->
      Properties_menu.menuitem
        ~icon:(if asc then "arrow-up" else "arrow-down")
        label (fun () ->
          Properties_state.close_overlays ();
          set_column_sort inst c asc))
    [ ((I.t "view.table/sort-ascending"), true); ((I.t "view.table/sort-descending"), false) ]

let hideable_column (c : V.column) =
  c.V.c_id <> "select" && c.V.c_id <> "id" && not c.V.c_disable_hide

let set_column_hidden inst (c : V.column) hidden_flag =
  if hideable_column c then begin
    V.update inst (fun s ->
        let hidden = V.effective_hidden s in
        { s with
          V.hidden_explicit = true
        ; V.hidden =
            (if hidden_flag then V.Sset.add c.V.c_id hidden
             else V.Sset.remove c.V.c_id hidden)
        });
    V.persist_hidden inst;
    refresh inst
  end

let hide_column inst (c : V.column) =
  set_column_hidden inst c true

let simple_column_menu_items inst (c : V.column) =
  (if sortable c then sort_menu_items inst c else [])
  @ (if hideable_column c then
       [ P.MItem ((I.t "view.table/hide-in-view"), fun () -> hide_column inst c) ]
     else [])

let pinned_columns_ident = "logseq.property.table/pinned-columns"

(* cljs header-cp pin option: toggles membership in the view entity's
   pinned-columns (values are property db/ids) *)
let toggle_pin inst (c : V.column) (p : W.t) =
  match Properties_data.entity_id_of p with
  | Some pid ->
      let vu = (V.get inst).V.view_uuid in
      if V.Sset.mem c.V.c_id (V.get inst).V.pinned then begin
        V.update inst (fun s ->
            { s with V.pinned = V.Sset.remove c.V.c_id s.V.pinned });
        Properties_data.delete_property_value ~block_uuid:vu
          ~ident:pinned_columns_ident ~value:(W.Int pid)
        |> ignore
      end
      else begin
        V.update inst (fun s ->
            { s with V.pinned = V.Sset.add c.V.c_id s.V.pinned });
        Properties_data.set_block_property ~block_uuid:vu
          ~ident:pinned_columns_ident ~value:(W.Int pid)
        |> ignore
      end;
      refresh inst
  | None -> ()

(* cljs table-options trailing the property dropdown: sort items (when
   sortable) then Pin/Unpin (when the property has a db/id) *)
let column_menuitem_els inst (c : V.column) (p : W.t) =
  let sort = if sortable c then sort_menuitem_els inst c else [] in
  let pin =
    match Properties_data.entity_id_of p with
    | Some _ ->
        [ Properties_menu.menuitem ~icon:"pin"
            (if V.Sset.mem c.V.c_id (V.get inst).V.pinned
             then (I.t "view.table/unpin")
             else (I.t "view.table/pin"))
            (fun () ->
              Properties_state.close_overlays ();
              toggle_pin inst c p) ]
    | None -> []
  in
  let hide =
    if hideable_column c then
      [ Properties_menu.menuitem ~icon:"eye-off"
          (I.t "view.table/hide-in-view")
          (fun () ->
            Properties_state.close_overlays ();
            hide_column inst c) ]
    else []
  in
  sort @ pin @ hide

(* Resolve the tag page that owns this table instance, not whichever page
   happens to be current. The async path is invalidated by navigation,
   a view switch/refetch, or the instance unmounting. *)
let with_tag_owner inst ?(alive = fun () -> true) uuid f =
  let current = V.current_view inst in
  let generation = !(inst.V.data_gen) in
  let live () = alive () && current () && !(inst.V.data_gen) = generation in
  let open_owner owner_id owner_title =
    if live () then f owner_id owner_title
  in
  match !Runtime.current_page with
  | Some page when page.Model.page_uuid = Some uuid ->
      open_owner page.Model.page_db_id page.Model.page_title
  | _ ->
      let open Promise_ext in
      ignore
        ((let* owner = Properties_data.entity_by_uuid uuid in
          if live () then begin
            let owner = Properties_data.untag owner in
            open_owner
              (Properties_data.entity_id_of owner)
              (Option.value ~default:"" (Properties_data.entity_title_of owner))
          end;
          Js.Promise.resolve ())
         |> Js.Promise.catch (fun _ ->
           Ui_services.log_error_message "[views] property owner lookup failed";
           Js.Promise.resolve ()))

(* cljs header-cp: property columns open one .ls-property-dropdown —
   sort more-options first, then the configure list, no title *)
let open_property_menu inst ~anchor (c : V.column) (p : W.t) =
  let owner_uuid =
    match inst.V.kind with
    | V.KTagPage u | V.KPropertyPage u -> u
    | _ -> ""
  in
  let open_with_owner owner_id owner_title =
    Properties_menu.open_menu ~anchor ~owner_uuid
      ~owner_id
      ~owner_is_tag:
        (match inst.V.kind with V.KTagPage _ -> true | _ -> false)
      ~owner_title
      ~refresh:(fun () -> refresh inst)
      ~more_options:(column_menuitem_els inst c p)
      ~with_title:false
      (W.Map
         [ (W.Keyword "property", p)
         ; (W.Keyword "property-id", W.Keyword c.V.c_id) ])
  in
  match inst.V.kind with
  | V.KTagPage uuid ->
      with_tag_owner inst
        ~alive:(fun () -> anchor.Ui_services.connected ())
        uuid open_with_owner
  | _ -> open_with_owner (Properties_data.entity_id_of p) c.V.c_name

(* open the column menu with the header cell as anchor — the cell carries
   an id so the click handler can resolve the live element *)
let header_cell_id ?group_key inst (c : V.column) =
  let group = match group_key with Some key -> key ^ "-" | None -> "" in
  "vhc-" ^ string_of_int inst.V.id ^ "-" ^ group ^ c.V.c_id

let fitted_label c row_uuid blk =
  if c.V.c_id = "file" then
    let ext = Option.value (W.map_get_string blk "logseq.property.asset/type") ~default:"" in
    if Asset_dom.is_image ext then "" else file_label ~row_uuid ~ext blk
  else
  let value = fmt_cell_value c (cell_value blk c) in
  if c.V.c_id = "block/title" && code_title blk then code_caption value
  else if c.V.c_id <> "block/title" || not (String.contains value '[') then value
  else
    Edit_runs.runs value
    |> List.map (fun (run : Edit_runs.run) ->
         match run.kind with
         | Plain -> run.text
         | Atomic -> run.display
         | Delim -> "")
    |> String.concat ""

let fitted_column_width ~apple (s : V.vstate) (c : V.column) =
  let labels = all_row_uuids s |> List.filter_map (fun uuid ->
    Option.map (fitted_label c uuid) (Hashtbl.find_opt s.blocks uuid)) in
  let font_family = Settings_state.application_font_family ~apple () in
  let measure = Platform.text_width ~font_family in
  match measure ~font_size:"0.875rem" [c.c_name], measure ~font_size:"1rem" labels with
  | Some header, Some body ->
      let sort = if List.exists (fun item -> item.V.s_id = c.c_id) s.sorting then 28 else 0 in
      let header_width = int_of_float (Float.ceil header) + 14 + 5 + sort in
      let content = max header_width (int_of_float (Float.ceil body)) in
      (* Both cells have eight points of padding per side and a divider. *)
      Some (max 40 (min 500 (content + 17)))
  | _ -> None

(* Measure the complete tag result without expanding the viewport or its cache. *)
let fit_rows inst (state : V.vstate) ~current fit =
  if not (V.more_object_rows inst state.data) then fit state
  else
    (V.ops ()).V.o_full_action_rows inst (function
      | Ok data when current () ->
          let full = {state with V.data} in
          let missing = List.filter (fun id -> not (Hashtbl.mem full.blocks id))
            (all_row_uuids full) in
          if missing = [] then fit full
          else Views_db.get_blocks missing ~metadata:true (fun entities ->
            if current () then begin
              let blocks = Hashtbl.copy full.blocks in
              List.iter (fun entity ->
                Option.iter (fun id -> Hashtbl.replace blocks id entity)
                  (W.map_get_uuid entity "block/uuid")) entities;
              if List.for_all (Hashtbl.mem blocks) missing then fit {full with blocks}
            end)
      | _ -> ())

let resize_handle ~start_resize inst (c : V.column) : t =
 Lui_elements.custom (fun context parent ->
  let mounted_node = ref None in
  (* Box pointer events do not include the platform click count. *)
  let can_fit = match inst.V.kind with V.KQuery _ | V.KTagPage _ -> true | _ -> false in
  let fit_request = ref 0 in
  let last_click = ref None in
  let dragged = ref false in
  let move owner x =
    V.update inst (fun s ->
      (match s.V.table_resize with
       | Some resize when resize.resize_owner = owner && abs_float (x -. resize.resize_x) > 1. ->
           dragged := true
       | _ -> ());
      if can_fit && not !dragged then s else V.move_table_resize s ~owner ~x)
  in
  let finish owner commit =
    let s = V.get inst in
    match s.V.table_resize with
    | Some resize when resize.V.resize_owner = owner ->
        let previous = !last_click in
        last_click := None;
        let cancel () = V.set inst (V.finish_table_resize s ~owner ~commit:false) in
        let save state width =
          let table_resize = Some {resize with resize_preview = width} in
          V.set inst (V.finish_table_resize {state with V.table_resize} ~owner ~commit:true);
          V.persist_sized inst in
        if not commit || resize.resize_view <> s.view_uuid then cancel ()
        else if can_fit && not !dragged then begin
          cancel ();
          let now = Js.Date.now () in
          match previous with
          | Some (view, time) when view = s.view_uuid && now -. time <= 500. ->
              let apple = Lui_ui.host context = L.SwiftUIHost in
              let request = !fit_request and gen = !(inst.V.data_gen) in
              let current () =
                let live = V.get inst in
                request = !fit_request && V.fetch_fresh inst gen && live.view_uuid = view
                && live.table_resize = None && live.sized == s.sized in
              fit_rows inst s ~current (fun full ->
                Option.iter (save (V.get inst)) (fitted_column_width ~apple full c))
          | _ -> last_click := Some (s.view_uuid, now)
        end
        else if resize.resize_preview = resize.resize_width then cancel ()
        else save s resize.resize_preview
    | _ -> ()
  in
  let node =
    Lui_elements.mount context ?parent
      (Ui_components.with_props
      [Ui_components.Prop.position `absolute
      ;Ui_components.Prop.inset_top 0.
      ;Ui_components.Prop.inset_right 0.
      ;Ui_components.Prop.hover_opacity 0.85
      ;Ui_components.Prop.pressed_opacity 1.]
      (row ~style_class:"ls-table-resize-handle" ~width:handle_width ~height:32
        ~min_width:handle_width ~main:`end_ ~cross:`center ~opacity:0.
        ~data_attrs:["data-no-dnd", "true"]
        ~pointer_capture:true
        ~on_pointer_down:(fun detail ->
          if detail.L.button = 0 then
              let owner = Option.get !mounted_node in
              incr fit_request;
              dragged := false;
              V.update inst (start_resize c ~owner ~x:detail.L.x))
        ~on_pointer_move:(fun detail ->
              let owner = Option.get !mounted_node in
              move owner detail.L.x)
        ~on_pointer_up:(fun detail ->
              let owner = Option.get !mounted_node in
              move owner detail.L.x;
              finish owner true)
        ~on_pointer_cancel:(fun _ -> finish (Option.get !mounted_node) false)
        [Ui_parts.hit_transparent
           (box ~width:2 ~height:24 ~corner_radius:1
              ~background:"var(--lx-accent-09, var(--ls-link-text-color))" [])]))
  in
  mounted_node := Some node;
  Signal.on_dispose context.Lui_ui.ui_scope (fun () ->
    incr fit_request;
    let s = V.get inst in
    match s.V.table_resize with
    | Some resize when resize.V.resize_owner = node ->
        (* Disposal already runs inside the scheduler flush. *)
        Signal.set inst.V.st (V.finish_table_resize s ~owner:node ~commit:false)
    | _ -> ());
  node)

let header_cell ~start_resize ?(preview = false) ?rows ?start_drag ?drag_pointer ?group_key inst (c : V.column) : t =
  (if Ui_services.env_publishing () then
    box [ text ~value:c.V.c_name [] ]
   else
  let fg = "hsl(var(--muted-foreground))" in
  match c.V.c_id with
  | "select" ->
      Ui_components.with_props
        [ Ui_components.Prop.font_size "0.875rem"
        ; Ui_components.Prop.line_height "1.25rem"
        ; Ui_components.Prop.font_weight 500
        ; Ui_components.Prop.border_width 0
        ; Ui_components.Prop.hover_background (if preview then "transparent" else "hsl(var(--muted) / 0.5)") ]
        (box ~style_class:"ls-table-header-cell"
           ~foreground:fg
           [ header_select_cell ?rows inst ])
  | _ ->
      let menu () =
        match c.V.c_prop with
        | Some p -> (
            match Ui_services.dom_by_id (header_cell_id ?group_key inst c) with
            | Some anchor -> open_property_menu inst ~anchor c p
            | None -> ())
        | None ->
            if sortable c || hideable_column c then
              match Ui_services.dom_by_id (header_cell_id ?group_key inst c) with
              | Some anchor ->
                  ignore
                    (P.show_menu ~anchor
                       ~cls_prefix:"ls-property-dropdown "
                       (simple_column_menu_items inst c))
              | None -> ()
      in
      let dragged () =
        match drag_pointer with
        | Some pointer -> Drag_drop.Pointer.dragged pointer
        | None -> false
      in
      let cell =
        Ui_components.with_props
             [ Ui_components.Prop.font_size "0.875rem"
             ; Ui_components.Prop.line_height "1.25rem"
             ; Ui_components.Prop.font_weight 500
             ; Ui_components.Prop.cursor `pointer
             ; Ui_components.Prop.position `relative
             ; Ui_components.Prop.padding_right 1
             ; Ui_components.Prop.shadow "inset -1px 0 0 hsl(var(--border))"
             ; Ui_components.Prop.hover_background (if preview then "transparent" else "hsl(var(--muted) / 0.5)") ]
             (row ~cross:`center ~style_class:"ls-table-header-cell"
                ~accessibility_identifier:(header_cell_id ?group_key inst c)
                ~foreground:fg
                ?on_pointer_down:start_drag
                [ header_controls inst c ~dragged ~menu
                ; resize_handle ~start_resize inst c ])
      in
      cell)

(* ---------- action bar ---------- *)

let expand_pdf_selection (s : V.vstate) uuids =
  if not s.V.asset_class then uuids
  else
    let seen = Hashtbl.create (List.length uuids) in
    List.concat_map
      (fun uuid ->
         uuid
         :: List.filter
              (fun child -> not (V.Sset.mem child s.V.table_excluded))
              (pdf_row_children s uuid))
      uuids
    |> List.filter (fun uuid ->
         if Hashtbl.mem seen uuid then false
         else (Hashtbl.replace seen uuid (); true))

let pdf_action_uuid (s : V.vstate) uuid =
  match V.Smap.find_opt uuid s.V.pdf_annotations with
  | Some annotation -> Option.value ~default:uuid (W.map_get_uuid annotation "block/uuid")
  | None -> uuid

let action_row_uuids (s : V.vstate) =
  let uuids =
    expand_pdf_selection s (selected_row_uuids s)
    |> List.map (pdf_action_uuid s)
  in
  let seen = Hashtbl.create (List.length uuids) in
  List.filter (fun uuid ->
    if Hashtbl.mem seen uuid then false
    else (Hashtbl.replace seen uuid (); true)) uuids

let with_full_selection ?(include_parents = false) inst ~scope action =
  let initial = V.get inst in
  if initial.V.table_action_pending = None && not (selection_loading inst initial) then begin
    let epoch = initial.V.table_selection_epoch + 1 in
    let gen = !(inst.V.data_gen) in
    let revision = (Runtime.model ()).Model.context_revision in
    let repo = Runtime.repo () and route = Runtime.route () in
    let view = initial.V.view_uuid and context = V.ctx_of inst in
    let live = ref true in
    let current () =
      let s = V.get inst in
      !live && (Runtime.model ()).Model.context_revision = revision &&
      Runtime.repo () = repo && Runtime.route () = route &&
      V.fetch_fresh inst gen && s.V.view_uuid = view && V.ctx_of inst = context &&
      s.V.table_selection_epoch = epoch in
    let finish () =
      if (V.get inst).V.table_action_pending = Some epoch then
        V.update inst (fun s -> { s with V.table_action_pending = None }) in
    let fail () =
      let notify = current () in
      finish ();
      if notify then Toast.error (I.t "view/error") in
    V.update inst (fun s -> { s with V.table_selection_epoch = epoch
      ; table_action_pending = Some epoch });
    Signal.on_dispose scope (fun () ->
      live := false;
      let s = V.get inst in
      if s.V.table_action_pending = Some epoch then
        Signal.set inst.V.st { s with V.table_action_pending = None });
    let rows_loaded = function
      | Error _ -> fail ()
      | Ok data when current () ->
          let state = { initial with V.data } in
          let base_uuids = selected_row_uuids state in
          let uuids = action_row_uuids state in
          if initial.V.table_offset <> None && List.length base_uuids <> selected_row_count initial then fail ()
          else if uuids = [] then finish ()
          else
          let need_parents = include_parents && inst.V.kind <> V.KAllPages && List.length uuids > 1 in
          Views_db.get_blocks uuids ~metadata:true ~breadcrumb_for:(fun _ -> need_parents)
            ~on_error:fail (fun entities ->
            if current () then begin
              let blocks = Hashtbl.create (List.length uuids) in
              List.iter (fun entity ->
                match Option.bind (W.get entity "block/uuid") W.as_uuid with
                | Some uuid -> Hashtbl.replace blocks uuid entity
                | None -> ()) entities;
              if not (List.for_all (Hashtbl.mem blocks) uuids) then fail ()
              else begin
                finish ();
                if current () then action { state with V.blocks } current
              end
            end else finish ())
      | Ok _ -> finish () in
    let offscreen = initial.V.table_offset <> None &&
      List.length (selected_row_uuids initial) <> selected_row_count initial in
    if initial.V.table_select_all || offscreen then (V.ops ()).V.o_full_action_rows inst rows_loaded
    else rows_loaded (Ok initial.V.data)
  end

let page_row_uuids (s : V.vstate) =
  List.filter (fun uuid -> is_page_row (Hashtbl.find s.V.blocks uuid)) (action_row_uuids s)

let delete_selected inst s current () =
  let prepare owner =
  if current () then begin
    let built_in entity = W.get entity "logseq.property/built-in?" = Some (W.Bool true) in
    let sel = List.filter (fun uuid -> not (built_in (Hashtbl.find s.V.blocks uuid)))
        (action_row_uuids s) in
    let sel_set = V.Sset.of_list sel in
    let pages = List.filter (fun uuid -> V.Sset.mem uuid sel_set) (page_row_uuids s) in
    let page_set = V.Sset.of_list pages in
    let blocks = List.filter (fun u -> not (V.Sset.mem u page_set)) sel in
    let owner_ident = Option.bind owner (fun entity -> Option.bind (W.get entity "db/ident") Wr.ident_of_value) in
    let need_confirm =
      pages <> [] && (match inst.V.kind with
        | V.KAllPages | V.KQuery _ -> true
        | V.KTagPage _ -> owner_ident <> Some "logseq.class/Page"
        | _ -> false) in
    let keep_selection = match inst.V.kind, owner with
      | V.KPropertyPage _, Some entity -> built_in entity
      | _ -> false in
    let do_delete () = if current () then begin
      let page_operations =
        if need_confirm then
          List.map (fun page -> Outliner_ops.op "delete-page" [W.Uuid page; W.Map []]) pages
        else match inst.V.kind, owner_ident with
          | V.KPropertyPage _, Some ident when not keep_selection ->
              List.map (fun page -> Outliner_ops.remove_block_property page ident) pages
          | _ -> [] in
      let operations = (if blocks = [] then [] else [Outliner_ops.delete_blocks blocks]) @ page_operations in
      if operations = [] then begin
        if not keep_selection then V.update inst V.table_clear_selection
      end else begin
        let open Promise_ext in
        ignore ((let* result = Outliner_ops.apply_result operations in
          (match result with
           | Some _ when current () && not keep_selection ->
               V.update inst V.table_clear_selection;
               refresh inst
           | _ -> ());
          Js.Promise.resolve ()) |> Js.Promise.catch (fun _ -> Js.Promise.resolve ()))
      end
    end in
    if need_confirm then
      let names =
        List.filter_map
          (fun u ->
            match Hashtbl.find_opt s.V.blocks u with
            | Some blk -> (
                match Wr.prop_text (cell_value blk (title_column ())) with
                | "" -> None
                | t -> Some t)
            | None -> None)
          pages
      in
      let details =
        List.mapi (fun index name -> Printf.sprintf "%d. %s" (index + 1) name) names
        |> String.concat "\n" in
      let confirm_label = match pages with
        | [_] -> I.t "page/delete"
        | _ -> I.t1 "page.delete/batch-confirm-action" (string_of_int (List.length pages)) in
      Dialogs_state.ask ~title:(I.t "page.delete/batch-confirm-title") ~confirm_label
        ~warning:(I.t "page.delete/incoming-links-warning")
        ~desc:(I.total (List.length pages)) ~details ~destructive:true
        ~on_confirm:do_delete ()
    else do_delete ()
  end in
  match inst.V.kind with
  | V.KTagPage uuid | V.KPropertyPage uuid ->
      let open Promise_ext in
      ignore ((let* owner = Properties_data.entity_by_uuid uuid in
        (match Properties_data.untag owner with
         | W.Map _ as owner -> prepare (Some owner)
         | _ -> if current () then Toast.error (I.t "view/error"));
        Js.Promise.resolve ()) |> Js.Promise.catch (fun _ ->
          if current () then Toast.error (I.t "view/error"); Js.Promise.resolve ()))
  | _ -> prepare None

let copy_selected inst s current =
  let ids = action_row_uuids s in
  let block uuid = Hashtbl.find s.V.blocks uuid in
  let is_page uuid = is_page_row (block uuid) in
  let copy =
    if List.for_all is_page ids then
      let titles = List.map (fun uuid -> Wr.prop_text (cell_value (block uuid) (title_column ()))) ids in
      Ui_task.bind (Ui_services.clipboard_write_text (String.concat "\n" titles))
        (fun () -> Ui_task.resolve None)
    else
      (* A selected ancestor already exports this row in its subtree. *)
      let selected = V.Sset.of_list ids in
      let root uuid =
        let parents = Option.fold ~none:[] ~some:W.elems
            (W.get (block uuid) "block.temp/reference-breadcrumb") in
        not (List.exists (fun parent ->
          Option.fold ~none:false ~some:(fun id -> V.Sset.mem id selected)
            (W.map_get_uuid parent "block/uuid")) parents) in
      let data = Editor_actions.block_clipboard ~repo:(Runtime.repo ()) ~cut:false
          ~include_page_content:(List.exists is_page ids) (List.filter root ids) in
      Ui_task.bind (Ui_services.clipboard_write_blocks ~cut:false data) (fun () ->
        Ui_task.bind data (fun content -> Ui_task.resolve (Some content)))
  in
  ignore (Ui_task.catch
    (Ui_task.bind copy (fun content ->
      if current () then begin
        Editor_state.clipboard := content;
        V.update inst V.table_clear_selection
      end;
      Ui_task.resolve ()))
    (fun _ -> if current () then Toast.error (I.t "view/error"); Ui_task.resolve ()))

(* Selected table rows share one property workflow target. *)
let property_target s =
  match action_row_uuids s with
  | [] -> None
  | u :: _ as us ->
      Some { Properties_dialog.uuid = u; uuids = us; db_id = None; is_tag = false; title = "" }

let set_tags_dlg s current =
  match action_row_uuids s with
  | [] -> ()
  | u :: _ as us ->
      let open Promise_ext in
      ignore ((let* property = Properties_data.entity
          (W.List [W.Keyword "db/ident"; W.Keyword "block/tags"]) in
        if current () then
          (match Properties_data.untag property with
           | W.Map _ as property ->
               Properties_dialog.open_dialog ~phase:(Properties_dialog.Value_edit property)
                 { Properties_dialog.uuid = u; uuids = us; db_id = None; is_tag = false; title = "" }
           | _ -> Toast.error (I.t "view/error"));
        Js.Promise.resolve ()) |> Js.Promise.catch (fun _ ->
          if current () then Toast.error (I.t "view/error"); Js.Promise.resolve ()))

let action_bar ?header_inset ?(select_all = false) inst : t =
 Lui_elements.scoped (fun ctx ->
  let scope = ctx.Lui_ui.ui_scope in
  let isig = sig_of inst in
  let action_style =
    Slot_style.merge
      (Slot_style.typography ~font_size:"12px" ~line_height:"16px" ())
      (Slot_style.make ~focus_shadow:"inset 0 0 0 2px hsl(var(--ring))" ())
  in
  let action ?icon ?text ?width ~label on_press =
    let disabled (s : V.vstate) = s.V.table_action_pending <> None in
    let handle_press () = if (V.get inst).V.table_action_pending = None then on_press () in
    match text, icon with
      | Some text, icon ->
          Ui_components.button ~variant:`outline ?icon ~text ?width ~label ~height:30 ~padding_vertical:0
            ~padding_horizontal:8 ~border_width:0 ~corner_radius:0
            ~style:action_style
            ~disabled:(reactive disabled isig) ~on_press:handle_press []
      | None, Some icon ->
          Ui_components.icon_button ~variant:`outline ~icon ?width ~label ~height:30 ~padding_vertical:0
            ~padding_horizontal:8 ~border_width:0 ~corner_radius:0
            ~style:action_style
            ~disabled:(reactive disabled isig) ~on_press:handle_press []
      | None, None -> assert false
  in
  let property_action ~remove key =
    let label = I.t (if remove then "property/unset-property" else "property/set-property") in
    Properties_dialog.trigger ~key ~remove ~target:(fun () -> None)
      (fun _ -> Ui_components.button ~variant:`outline ~text:label ~label
        ~height:30 ~padding_vertical:0 ~padding_horizontal:8 ~border_width:0 ~corner_radius:0
        ~style:action_style
        ~disabled:(reactive (fun (s : V.vstate) -> s.V.table_action_pending <> None) isig)
        ~on_press:(fun () ->
        if (V.get inst).V.table_action_pending = None then
        match !(Properties_dialog.current) with
        | Some dialog when dialog.Properties_dialog.d_placement = Properties_dialog.Trigger key ->
            Properties_dialog.close ()
        | _ -> with_full_selection inst ~scope (fun state current ->
            match property_target state with
            | Some target when current () ->
                Properties_dialog.open_at ~remove ~phase:Properties_dialog.Prop_select
                  (Properties_dialog.Trigger key) target
            | _ -> ())) []) in
  let placement =
    let open Ui_components.Prop in
    match header_inset with
    | Some left -> [ position `absolute; inset_left left; inset_top 1.; z_index 9 ]
    | None -> [ margin_left 32; margin_top 1 ]
  in
  let tools =
         toolbar ~style_class:"table-action-bar" ~orientation:`horizontal
           ~label:(I.t "view.table/selection-actions-label")
           ~gap:0 ~height:32 ~padding:0
           ~background:"var(--lx-gray-01, var(--ls-primary-background-color, var(--rx-gray-01)))"
           ~border_width:0 ~corner_radius:0
           [
             toolbar_text ~padding_horizontal:8 ~margin_right:4
               ~style:(Slot_style.typography ~font_size:"14px" ~line_height:"20px" ())
               ~value:
                 (reactive
                    (fun (s : V.vstate) ->
                      if s.V.table_action_pending <> None then I.t "ui/loading"
                      else I.selected_count (selected_row_count s))
                    isig)
               [];
             (* A single rounded frame supplies the one-pixel seams. *)
             toolbar_button_group ~style:(Slot_style.make ~overflow:`hidden ())
                  ~gap:1 ~padding:1 ~height:32
                  ~background:"hsl(var(--border))" ~border_width:0 ~corner_radius:6
                  [ action ~label:(I.t "property/set-tags") ~icon:(`app "hash") ~width:29
                      (fun () -> with_full_selection inst ~scope set_tags_dlg)
                  ; action ~label:(I.t "ui/copy") ~text:(I.t "ui/copy")
                      (fun () -> with_full_selection ~include_parents:true inst ~scope (copy_selected inst))
                  ; property_action ~remove:false (Printf.sprintf "table-%d-set-property" inst.V.id)
                  ; property_action ~remove:true (Printf.sprintf "table-%d-unset-property" inst.V.id)
                  ; action ~label:(I.t "ui/delete") ~icon:(`app "trash") ~width:29
                      (fun () -> with_full_selection inst ~scope (fun s current -> delete_selected inst s current ())) ];
           ] in
  let content =
    if select_all then
      row ~cross:`center
        [header_select_cell ~id:(Printf.sprintf "gallery-%d-select-all" inst.V.id) inst; tools]
    else tools in
  if_ ~test:(reactive (fun s -> selected_row_count s > 0) isig)
    (Ui_components.with_props placement (box ~key:"tac" [content])))

(* ---------- table ---------- *)

(* dnd-kit a11y nodes — the screen-reader drag instructions. Hidden
   via the .ls-dnd-a11y / .ls-dnd-live classes (the old inline styles
   moved to lui-overlay.css); imperative lookups key on the
   DndDescribedBy-*/DndLiveRegion-* ids *)
let dnd_described n : t =
  box ~accessibility_identifier:("DndDescribedBy-" ^ n)
    ~style_class:"ls-dnd-a11y" ~display:`none
    [ text
        ~value:
          "To pick up a draggable item, press the space bar. While \
           dragging, use the arrow keys to move the item. Press space \
           again to drop the item in its new position, or press escape \
           to cancel."
        [] ]

let dnd_live n : t =
  box ~accessibility_identifier:("DndLiveRegion-" ^ n)
    ~style_class:"ls-dnd-live" ~display:`none
    ~data_attrs:
      [ ("role", "status"); ("aria-live", "assertive")
      ; ("aria-atomic", "true") ]
    []

(* class-objects tables show the add-property column in their header.
   Keep the owning tag uuid: the current route page is not the owner when
   the table is mounted in a pane. *)
let show_add_property inst =
  match inst.V.kind with
  | V.KTagPage uuid -> Some uuid
  | V.KPropertyPage _ | V.KAllPages | V.KQuery _ | V.KLinkedRefs
  | V.KUnlinkedRefs ->
      None

(* rows are (uuid, block) items — the block rides along so a content
   change makes a fresh item value; `keyed` remounts on a key change and
   Virt_list bumps its per-key render version *)
type row_item = string * W.t

let row_item_of s u =
  ( u
  , match Hashtbl.find_opt s.V.blocks u with
    | Some b -> b
    | None -> W.Map [] )

let flat_items (s : V.vstate) = List.map (row_item_of s) (all_row_uuids s)

let keyed_row_key (u, blk) =
  u ^ "|" ^ string_of_int (Hashtbl.hash blk)

let table_row_navigation inst ~group_key ~row_uuid ~columns = function
  | {key; _} ->
    (match key with
    | "Enter" ->
        Layout_state.open_beside row_uuid;
        V.update inst V.table_clear_selection
    | "ArrowLeft" | "ArrowRight" as arrow ->
        let cells = List.filter (fun c -> c.V.c_id <> "select") columns in
        let pick = List.nth_opt (if arrow = "ArrowLeft" then cells else List.rev cells) 0 in
        Option.iter (focus_cell inst ~group_key row_uuid) pick
    | "Escape" ->
        (* Dev clears block selection, not the checkbox row selection. *)
        ()
    | _ -> ())

(* cljs table-row: .ls-table-row.ls-block[blockid][data-id]
   — the imperative side still reads `blockid`/data-id off .ls-block
   rows (dnd/block_dnd, editor/block_selection, popups context menu +
   block picker). `blockid` sits outside the ~data_attrs whitelist, so
   the row is a dom div carrying the raw attrs (same channel the
   outline rows use). *)
let table_row_height = 33

let table_bottom_padding = 38
let table_height rows = 34 + table_row_height * List.length rows + table_bottom_padding

let row_props =
  [ Ui_components.Prop.padding_bottom 1
  ; Ui_components.Prop.shadow "inset 0 -1px 0 hsl(var(--border))" ]

(* Preserve the table shell and geometry while scrolling. Only newly
   crossed rows defer their focus targets and editor subscriptions. *)
let preview_row inst columns (uuid, block) =
  let state = V.get inst in
  let cell c =
    let width = column_width state c in
    let content = match c.V.c_id with
      | "select" -> []
      | ("block/created-at" | "block/updated-at") when Platform.desktop ->
          [text ~line_clamp:1 ~text_overflow:`ellipsis ~overflow:`hidden
             ~value:(fmt_cell_value c (cell_value block c)) []]
      | "block/title" ->
          [table_title ~uuid ~block (Wr.prop_text (cell_value block c))]
      | _ -> [cell_content inst ~row_uuid:uuid ~blk:block c] in
    Ui_components.with_props (cell_props c)
      (row ~width ~min_width:width ~cross:`center ~style_class:"ls-table-cell" content) in
  Ui_components.with_props row_props
    (row ~height:table_row_height ~min_height:table_row_height ~max_height:table_row_height
       ~cross:`stretch ~style_class:"ls-table-row ls-block"
       (List.map cell columns))

let row_el ?(shown = fun _ -> None) ?(reuse = false) ~rows ~group_key inst columns item : t =
 Lui_elements.scoped (fun ctx ->
  let row_uuid, _ = Signal.get item in
  let sel_sig = row_selection ctx inst item in
  let attrs = cell_attributes ctx sel_sig in
  let cell (c, width) =
    item_cell ~rows ?shown:(shown c) ~in_row:(width, attrs) ~reuse ~group_key inst item c in
  let row_background selected =
    if selected then "hsl(var(--muted))"
    else
      "var(--lx-gray-01, var(--ls-primary-background-color, var(--rx-gray-01)))"
  in
  let row_hover_background selected =
    if selected then "hsl(var(--muted))" else "hsl(var(--muted) / 0.5)"
  in
  let with_row_feedback ?background_signal ?hover_background_signal (element : t) : t =
    Ui_components.with_signal_props
      (List.filter_map Fun.id
         [ Option.map Ui_components.Prop.s_background background_signal
         ; Option.map Ui_components.Prop.s_hover_background hover_background_signal
         ])
      element
  in
  let pinned, free =
    List.partition (fun (c, _) -> is_pinned (V.get inst) c) columns
  in
  (* Only pinned cells need sticky positioning. A single native pinned cell
     can carry the same positioning directly; web keeps the shared wrapper
     queried by the DOM scroll-into-view path. *)
  let sticky_background =
    "var(--lx-gray-01, var(--ls-primary-background-color, var(--rx-gray-01)))" in
  let sticky_props =
    [ Ui_components.Prop.position `sticky
    ; Ui_components.Prop.inset_left 0.
    ; Ui_components.Prop.z_index 8 ]
  in
  let pinned_cells =
    match pinned with
    | [ only ] when Platform.desktop ->
        Ui_parts.string_prop L.StyleClass ~value:"sticky-columns"
          (Ui_components.with_props
             (Ui_components.Prop.background sticky_background :: sticky_props)
             (cell only))
    | _ ->
        Ui_components.with_props sticky_props
          (row ~style_class:"sticky-columns"
             ~background:sticky_background
             (List.map cell pinned)) in
  let add_property_spacer =
    if is_node_table inst && Option.is_some (show_add_property inst) then
      [ box ~key:"add-property-spacer" ~grow:1. ~min_width:add_property_width [] ]
    else [] in
  (Ui_parts.class_signal sel_sig
        (fun sel ->
          "ls-table-row ls-block" ^ if sel then " selected" else "")
        (Ui_components.with_props
              row_props
              (with_row_feedback
                 ~background:(reactive (fun selected -> row_background selected) sel_sig)
                 ~hover_background:
                   (reactive (fun selected -> row_hover_background selected) sel_sig)
              (row ?key:(if reuse then None else Some ("ls-tr-" ^ row_uuid)) ~cross:`stretch
                 ~container_relative_frame:`horizontal
                 ~height:table_row_height ~min_height:table_row_height
                 ~on_navigation_key:(fun event ->
                   table_row_navigation inst ~group_key ~row_uuid:(fst (Signal.get item))
                     ~columns:(List.map fst (pinned @ free)) event)
                 ~max_height:table_row_height ~transition:"background-color 150ms"
                 ~accessibility_identifier:(reactive (fun (uuid, _) -> "ls-block-" ^ uuid) item)
                 ~data_attrs:(reactive (fun (row_uuid, _) ->
                   [ ("data-blockid", row_uuid); ("data-id", row_uuid)
                   ; ("tabindex", "-1"); ("data-table-keyboard-nav", "true") ]) item)
                 (pinned_cells :: (List.map cell free @ add_property_spacer)))))))

(* Lists shorter than their initial viewport already fit in the eager
   window. Paginated streams always need a viewport for the end signal. *)
let initial_rows = 12

let virtualize_rows inst ~more count =
  inst.V.virtualize && (more ||
    Virt_list.enabled_min ~virtualize:true ~min:(initial_rows + 1) count)

let table_min_width inst cols s =
  let extra =
    if not (Ui_services.env_publishing ()) && Option.is_some (show_add_property inst)
    then add_property_width else 0 in
  List.fold_left (fun width c -> width + column_layout_min_width inst s c) extra cols

let row_stream ?(paginate = false) ?(live_rows = false) ?group_key
    inst cols uuids : t =
 Lui_elements.custom (fun ctx parent ->
  (* The stream owns each column's live width. Recycled cells borrow it
     for both dimensions and release only their own bindings. *)
  let columns = List.map (fun c ->
    c, Lui_ui.map ctx (fun state -> column_layout_width inst state c) (sig_of inst)) cols in
  let minimum = Lui_ui.map ctx (table_min_width inst cols) (sig_of inst) in
  let render_item rows ?shown ?reuse item =
    Ui_parts.int_prop L.MinWidth ~value:(reactive Fun.id minimum)
      (row_el ~rows ?shown ?reuse ~group_key inst columns item) in
  let render_row rows item : t =
    Lui_elements.scoped (fun ctx -> (render_item rows (Signal.constant ctx.ui_scheduler item)))
  in
  if (V.get inst).V.table_offset <> None && inst.V.virtualize then begin
    let as_window state =
      let first = Option.value state.V.table_offset ~default:0 in
      match state.V.data with
      | Wr.VFlat { rows; count; _ } ->
          Virt_list.{ first; count; items = Array.of_list (List.map (row_item_of state) rows) }
      | _ -> Virt_list.{ first = 0; count = 0; items = [||] }
    in
    let state = Logseq_el.own ctx
      (Signal.cutoff (fun (a : V.vstate) b ->
         a.data == b.data && a.blocks == b.blocks && a.table_offset = b.table_offset)
        (sig_of inst)) in
    let source = Logseq_el.own ctx (Signal.map as_window state) in
    let initial = V.get inst in
    let cached_gen = ref !(inst.V.data_gen) in
    let top = ref (if initial.V.table_offset = Some 0 then Some initial.V.data else None) in
    let recent = ref [] in
    let load_window ~offset ~limit ~first ~stop finish =
      let before = V.get inst in
      let current = V.current_view inst in
      let gen = !(inst.V.data_gen) in
      let fresh () = Ui_effect.alive ctx.Lui_ui.ui_scope && current ()
        && V.fetch_fresh inst gen && (V.get inst).V.data == before.V.data in
      let key =
        let fields = match V.ctx_of ~state:before inst with
          | W.Map fields -> fields
          | _ -> invalid_arg "View context must be a map" in
        Views_db.key_view_data before.V.view_uuid (W.Map
          ((W.kw "row-offset", W.Int offset)
          :: (W.kw "initial-row-count", W.Int limit)
          :: List.remove_assoc (W.kw "initial-row-count") fields))
      in
      if !cached_gen <> gen then begin
        cached_gen := gen;
        top := (if before.V.table_offset = Some 0 then Some before.V.data else None);
        recent := []
      end;
      let loaded offset = function
        | Wr.VFlat { previews; count; _ } as data when fresh () ->
            if offset = 0 then top := Some data
            else recent := (offset, data) :: List.take 2 (List.remove_assoc offset !recent);
            let install state = { state with V.data; blocks = previews
              ; table_offset = Some offset; items_count = count } in
            finish (Some (as_window (install before), fun () -> V.update inst install))
        | _ -> finish None in
      let candidates = match !top with
        | Some data -> (0, data) :: !recent
        | None -> !recent in
      let covers (start, data) = match data with
        | Wr.VFlat { rows; _ } -> start <= first && stop <= start + List.length rows
        | _ -> false in
      match List.find_opt covers candidates with
      | Some (start, data) -> loaded start data
      | None ->
          Ui_services.perf_mark "all-pages.window.request";
          Views_db.snapshots ~on_error:(fun () -> finish None) [Views_db.res key]
            ~f:(fun snapshot ->
              Ui_services.perf_mark "all-pages.window.response";
              match Views_db.snapshot_value snapshot key with
              | Some value when fresh () && W.get value "table-rows" <> None ->
                  loaded offset (Wr.decode_view_data value)
              | _ -> finish None)
    in
    let current = ref (Signal.get source) in
    let scheduler = ctx.Lui_ui.ui_scheduler in
    let rows = Signal.state scheduler
        (Array.to_list (Array.mapi (fun i item -> !current.first + i, item) !current.items)) in
    let count = Signal.state scheduler !current.count in
    let displayed = Signal.state scheduler 0. in
    let origin = ref 0. and viewport = ref 0. in
    let target = ref 0. and commit_offset = ref ignore in
    let active = ref true and in_flight = ref false in
    let row_height = float table_row_height and overscan = 5 in
    let span (window : _ Virt_list.window) offset =
      let row round px =
        min window.count (max 0 (int_of_float (round (px /. row_height)))) in
      row floor (offset -. !origin), row ceil (offset +. !viewport -. !origin)
    in
    let covers (window : _ Virt_list.window) offset =
      let first, stop = span window offset in
      first >= window.first && stop <= window.first + Array.length window.items
    in
    let mounted_window = ref !current in
    let mounted_start = ref !current.first in
    let mounted_stop = ref (!current.first + Array.length !current.items) in
    let show ?(publish = ignore) ?(force = false) (window : _ Virt_list.window) offset =
      let first, stop = span window offset in
      let win_start = window.first in
      let win_stop = window.first + Array.length window.items in
      let visible = max 1 (stop - first) in
      let mount_margin = max Virt_list.table_window_overscan (visible / 2 + 4) in
      let hysteresis = max 2 (mount_margin / 3) in
      let need_rows =
        force
        || window != !mounted_window
        || (first < !mounted_start + hysteresis && !mounted_start > win_start)
        || (stop > !mounted_stop - hysteresis && !mounted_stop < win_stop)
        || first < !mounted_start
        || stop > !mounted_stop
      in
      if need_rows then begin
        let start = max win_start (first - mount_margin) in
        let stop = min win_stop (stop + mount_margin) in
        mounted_window := window;
        mounted_start := start;
        mounted_stop := stop;
        Runtime.publish_together (fun () ->
          publish ();
          Signal.set count window.count;
          Signal.set displayed offset;
          Signal.set rows (List.init (max 0 (stop - start))
            (fun i -> let index = start + i in index, window.items.(index - window.first))))
      end else begin
        let changed = Signal.get (Signal.value displayed) <> offset in
        if changed then
          Runtime.publish_together (fun () ->
            publish ();
            Signal.set displayed offset)
        else publish ()
      end;
      !commit_offset offset
    in
    let rec move () =
      let window = !current in
      if covers window !target then show window !target
      else if !active && not !in_flight then begin
        let requested = !target in
        let first, stop = span window requested in
        let visible = max 1 (stop - first) in
        let displayed_first, _ = span window (Signal.get (Signal.value displayed)) in
        let margin =
          if abs (first - displayed_first) > visible then overscan else visible / 2 + overscan in
        let limit = min Views_wire.max_row_window (visible + 2 * margin) in
        let offset = max 0 (min (first - margin) (window.count - limit)) in
        in_flight := true;
        load_window ~offset ~limit ~first ~stop (fun result ->
          in_flight := false;
          if !active then
            match result with
            | Some (next, publish) when !current == window ->
                let next_offset =
                  if covers next !target then Some !target
                  else if covers next requested
                          && (requested -. Signal.get (Signal.value displayed))
                             *. (!target -. requested) > 0.
                  then Some requested
                  else None in
                Option.iter (fun offset ->
                  current := next;
                  show ~publish next offset) next_offset;
                if not (covers !current !target) && !target <> requested then move ()
            | _ when !current != window -> move ()
            | _ -> ())
      end
    in
    let subscription = Signal.subscribe ~emit_initial:false source (fun window ->
      if window <> !current then begin
        current := window;
        let max_offset = max 0. (!origin +. float window.count *. row_height -. !viewport) in
        let old_offset = Signal.get (Signal.value displayed) in
        let offset = min old_offset max_offset in
        if covers window offset then show window offset
        else if covers window 0. then show window 0.;
        target := min !target max_offset;
        let offset = Signal.get (Signal.value displayed) in
        if !target <> offset || not (covers window offset) then move ()
      end) in
    Signal.on_dispose ctx.ui_scope (fun () ->
      active := false;
      Signal.dispose_subscription subscription);
    let row_ids () = List.map (fun (_, (uuid, _)) -> uuid) (Signal.get (Signal.value rows)) in
    Lui_elements.mount ctx ?parent (Virt_list.windowed ~label:(I.t "nav.all-pages/label") ~entry_href:(Runtime.nav_hash "#/all-pages")
      ~row_height ~rows:(Signal.value rows) ~count:(Signal.value count)
      ~offset:(Signal.value displayed) ~key_of:fst ~render:(render_row row_ids)
      ~render_live:(render_item row_ids ~reuse:true)
      ~request:(fun offset -> target := offset; move ())
      ~on_viewport:(fun top size commit ->
        origin := top;
        viewport := size;
        commit_offset := commit;
        move ()))
  end else
  let items_sig =
    let row_state =
      Logseq_el.own ctx
        (Signal.cutoff (fun (a : V.vstate) b -> a.data == b.data && a.blocks == b.blocks)
           (Signal.value inst.V.st))
    in
    let last_raw_rows = ref (-1) in
    let last_visible_rows = ref (-1) in
    let pagination_probe =
      Signal.subscribe ~emit_initial:true row_state (fun (s : V.vstate) ->
        match live_rows, s.V.data with
        | true, Wr.VFlat { rows; count; _ } ->
            let raw_count = List.length rows in
            let visible_count = List.length (project_pdf_rows s rows) in
            let stalled =
              !last_raw_rows >= 0 && raw_count > !last_raw_rows
              && visible_count = !last_visible_rows && raw_count < count
            in
            last_raw_rows := raw_count;
            last_visible_rows := visible_count;
            if stalled then
              ignore (Ui_effect.timeout ~scope:ctx.ui_scope 0 (fun () ->
                (V.ops ()).V.o_load_more inst))
        | _ ->
            last_raw_rows := -1;
            last_visible_rows := -1)
    in
    Signal.on_dispose ctx.ui_scope (fun () ->
      Signal.dispose_subscription pagination_probe);
    let prev_items = ref (Hashtbl.create 0) in
    Logseq_el.own ctx
      (Signal.map
         (fun (s : V.vstate) ->
           let uuids = match live_rows, s.V.data with
             | true, Wr.VFlat { rows; _ } -> project_pdf_rows s rows
             | _ -> uuids in
           let prev = !prev_items in
           let next = Hashtbl.create (max 16 (List.length uuids)) in
           let items =
             List.map
               (fun u ->
                 let blk =
                   match Hashtbl.find_opt s.V.blocks u with
                   | Some b -> b
                   | None -> W.Map []
                 in
                 let item =
                   match Hashtbl.find_opt prev u with
                   | Some ((_, prev_blk) as cached) when prev_blk == blk -> cached
                   | _ -> (u, blk)
                 in
                 Hashtbl.replace next u item;
                 item)
               uuids
           in
           prev_items := next;
           items)
         row_state)
  in
  let row_ids () = List.map fst (Signal.get items_sig) in
  let items = Signal.get items_sig in
  (* a windowed fetch that has more rows server-side still needs the
     virt-end listener even under the virtualization threshold *)
  let more_rows =
    paginate
    ||
    match (V.get inst).V.data with
    | Wr.VFlat { count; _ } -> List.length items < count
    | _ -> false
  in
  (* Large embedded query tables share their parent scroller. Window their
     fixed-height rows rather than mounting hundreds of cell editors. *)
  let embedded_query_table = match inst.V.kind with
    | V.KQuery _ -> not inst.V.virtualize && List.length items >= 64
    | _ -> false in
  if embedded_query_table || virtualize_rows inst ~more:more_rows (List.length items)
  then
    (* Share one visibility signal per column across the recycled rows.
       Cell shells keep their full width, borders and keyboard targets. *)
    let render_live right =
      let pinned, free = List.partition (is_pinned (V.get inst)) cols in
      let visible = Logseq_el.own ctx (Signal.map2 (fun right state ->
        let width n c = n + column_width state c in
        let _, ids = List.fold_left (fun (x, ids) c ->
          width x c, if x < right then V.Sset.add c.V.c_id ids else ids)
          (List.fold_left width 0 pinned, V.Sset.empty) free in
        ids) right (sig_of inst)) in
      let columns = List.map (fun c ->
        c.V.c_id, Logseq_el.own ctx (Signal.map (V.Sset.mem c.V.c_id) visible)) free in
      render_item row_ids ~shown:(fun c -> List.assoc_opt c.V.c_id columns) ~reuse:true
    in
    Lui_elements.mount ctx ?parent (Virt_list.table ~initial_rows ~key_of:fst
      ~row_height:table_row_height ~items:items_sig
      ~on_end:(fun () -> (V.ops ()).V.o_load_more inst)
      ~render_live ~render:(render_row row_ids))
  else
    let live = keyed ~source:items_sig ~key:keyed_row_key ~cmp:String.compare
      ~mount:(fun item_sig -> render_row row_ids (Signal.get item_sig)) in
    let body = match inst.V.kind, Outline_viewport_state.fling_completion ctx with
      | V.KQuery _, Some settled when not inst.V.virtualize ->
          reactive (fun ready -> if ready then live else
            column ~min_width:0 (List.map (preview_row inst cols) (Signal.get items_sig))) settled
      | _ -> live in
    Lui_elements.mount ctx ?parent body)

let merge_column_order ~previous ~group ~in_group =
  let remaining = ref group in
  let rec loop seen acc = function
    | [] -> List.rev acc, seen
    | id :: rest ->
        if in_group id && List.mem id group then
          match !remaining with
          | next :: tail ->
              remaining := tail;
              loop (next :: seen) (next :: acc) rest
          | [] -> loop seen acc rest
        else if List.mem id seen then loop seen acc rest
        else loop (id :: seen) (id :: acc) rest
  in
  let merged, seen = loop [] [] previous in
  merged @ List.filter (fun id -> not (List.mem id seen)) !remaining

let resize_scroll_extent inst cols =
  let width (s : V.vstate) =
    match s.table_resize with
    | Some r when r.resize_preview < r.resize_width ->
        table_min_width inst cols { s with table_resize = None }
    | _ -> 0 in
  Ui_parts.int_prop L.MinWidth ~value:(reactive width (sig_of inst)) (box ~height:0 [])

(* the header — one static mount per body snapshot; sort arrow is a
   reactive prop off the inst signal *)
let table_header ?(preview = false) ?rows ?group_key inst cols : t =
 Lui_elements.scoped (fun ctx ->
  let scope = ctx.Lui_ui.ui_scope in
  let drag_pointer = Drag_drop.Pointer.create () in
  let drag_scope = ref None in
  let dispose_drag () =
    Option.iter Signal.dispose_scope !drag_scope;
    drag_scope := None in
  let cancel_drag () =
    Drag_drop.Pointer.cancel drag_pointer;
    dispose_drag () in
  Signal.on_unmount scope cancel_drag;
  let is_select c = c.V.c_id = "select" in
  let pinned, free =
    List.partition (fun c -> is_pinned (V.get inst) c) cols
  in
  let selection, pinned = List.partition is_select pinned in
  let selection_width =
    List.fold_left (fun width c -> width + column_size c) 0 selection |> float_of_int
  in
  let commit group c (p : Tab_reorder.preview) =
    let source = c.V.c_id in
    let without = List.filter_map (fun col ->
      if col.V.c_id = source then None else Some col.V.c_id) group in
    let visible_order = List.take p.to_index without @ [source] @ List.drop p.to_index without in
    let state = V.get inst in
    let source_pinned = is_pinned state c in
    let in_group id =
      (id = "select" || id = "id" || V.Sset.mem id state.V.pinned)
      = source_pinned
    in
    let missing = List.filter_map (fun col ->
      if is_select col || List.mem col.V.c_id state.V.ordered then None
      else Some col.V.c_id) (visible_columns state) in
    let previous = state.V.ordered @ missing in
    let ordered =
      merge_column_order ~previous ~group:visible_order ~in_group
    in
    (V.ops ()).V.o_reconfigure inst
      (fun s -> { s with V.ordered })
      (fun ~current ~previous:_ next after ->
        if current () then begin
          V.set inst next;
          V.write_ordered ~current next after
        end)
  in
  let start_column_drag motion group index c (detail : pointer_detail) =
    if detail.button = 0 then begin
      cancel_drag ();
      Drag_drop.Pointer.reset drag_pointer;
      if List.length group > 1 then begin
        let same_view = V.current_view inst in
        let reload = Runtime.capture_reload_origin () in
        let live () =
          Ui_effect.alive scope && same_view ()
          && Option.fold ~none:false ~some:Runtime.reload_origin_current reload
        in
        let latest_x = ref detail.x in
        let direction = ref 0 in
        let released = ref false in
        let layout = ref None in
        let clear () =
          dispose_drag ();
          Runtime.signal_set motion None in
        let update () =
          match !layout with
          | _ when not (live ()) -> clear ()
          | None -> ()
          | Some (slots, strip) ->
              let scroll = match strip with
                | None -> 0.
                | Some (el, left) ->
                    let x, _, _, _ = el.Ui_services.rect () in left -. x in
              let delta = !latest_x -. detail.x +. scroll in
              let p = Tab_reorder.preview ~gap:0. ~source:index ~delta slots in
              if !released then begin
                clear ();
                if p.from_index <> p.to_index then commit group c p
              end else if Runtime.signal_get motion <> Some p then
                Runtime.signal_set motion (Some p)
        in
        let scroll_step el left width () =
          let edge = width *. 0.2 in
          let x = !latest_x in
          let dx =
            if !direction > 0 then max 0. ((x -. left -. width +. edge) /. edge)
            else if !direction < 0 then min 0. ((x -. left -. edge) /. edge)
            else 0. in
          if dx <> 0. && live () then
            el.Ui_services.scroll_by (min 1. (max (-1.) dx) *. 24.) 0.;
          update ()
        in
        let start () =
          let scope = Signal.child_scope "column-drag" scope in
          drag_scope := Some scope;
          let cell = Ui_services.dom_by_id (header_cell_id ?group_key inst c) in
          let ancestor selector = Option.bind cell (fun el -> el.Ui_services.closest selector) in
          let measure column = Ui_services.dom_measure_rect (header_cell_id ?group_key inst column) in
          let measurements =
            let open Ui_task in
            let columns = all (Array.of_list (List.map measure group)) in
            let* scroll =
              let pinned = is_pinned (V.get inst) c in
              let strip = ancestor (if pinned then ".sticky-columns" else ".ls-table-header") in
              match ancestor ".ls-table-rows", strip with
                | Some port, Some strip ->
                    let viewport = Ui_services.dom_measure_element port in
                    let* origin, _, content_width, _ = Ui_services.dom_measure_element strip in
                    let* left, _, width, _ = viewport in
                    let available = if pinned then width -. selection_width else width in
                    if available > 0. && content_width > available then
                      resolve (Some ((strip, origin), scroll_step port left width))
                    else resolve None
                | _ -> resolve None in
            let* slots = columns in
            resolve (slots, scroll) in
          Ui_effect.task ~scope measurements
            ~ok:(fun (slots, scroll) ->
              layout := Some (slots, Option.map fst scroll);
              if not !released then Option.iter (fun (_, step) ->
                ignore (Ui_effect.interval ~scope 16 step)) scroll;
              update ())
            ~error:(fun _ -> clear ())
        in
        let move (event : Ui_services.ev) =
          if event.x <> !latest_x then direction := Float.compare event.x !latest_x;
          latest_x := event.x;
          if Option.is_some !drag_scope then update () else start () in
        Drag_drop.Pointer.start drag_pointer ~ghost:false ~distance:8. ~x:detail.x ~y:detail.y
          ~label:"" ~move
          ~drop:(fun event ->
            latest_x := event.x;
            released := true;
            update ())
          ~on_cancel:clear
      end
    end
  in
  (* A data refresh can replace the handlers on retained headers without
     changing their frames. Keep measurements for the lifetime of this view. *)
  let header_id = header_cell_id ?group_key inst in
  let start_resize c ~owner ~x (s : V.vstate) =
    let group = if is_pinned s c then pinned else free in
    let flexible col = flex_column inst col && not (V.Smap.mem col.V.c_id s.sized) in
    let width col =
      if flexible col then Hashtbl.find_opt inst.V.header_widths (header_id col)
      else Some (column_width s col) in
    let rec collect prefix = function
      | [] -> s
      | col :: rest ->
          match width col with
          | None -> s
          | Some width when col.c_id = c.V.c_id ->
              V.start_table_resize s ~owner ~column:c.c_id ~x ~width ~prefix
          | Some width ->
              collect (if flexible col then V.Smap.add col.c_id width prefix else prefix) rest
    in
    collect V.Smap.empty group
  in
  let group_cells group =
    let motion = Signal.state ctx.ui_scheduler None in
    let placement = Signal.value motion in
    List.mapi (fun index c ->
      let cell = header_cell ~start_resize ~preview ?rows ?group_key inst c
        ~start_drag:(start_column_drag motion group index c) ~drag_pointer in
      let lifted = function
        | Some p -> p.Tab_reorder.from_index = index
        | None -> false in
      let on_frame =
        if preview || not (flex_column inst c) then None else
        Some (fun (frame : Lui_event_payloads.frame) ->
          if frame.width > 0. then
            Hashtbl.replace inst.V.header_widths (header_id c) (int_of_float (Float.round frame.width))) in
      let wrapper =
        Ui_components.with_props [ Ui_components.Prop.position `relative ]
          (box ?on_frame ~background:(reactive (fun p ->
             if lifted p then "var(--lx-gray-03)" else "transparent") placement) [cell])
      in
      let wrapper = Ui_parts.string_prop L.Shadow ~value:(reactive (fun p ->
             if lifted p then "0 2px 8px hsl(var(--foreground) / 0.16)" else "none") placement) wrapper
        |> Tab_reorder.motion ~animate_idle_layout:false
             (Signal.constant ctx.ui_scheduler index) placement in
      with_header_column_width inst c wrapper) group
  in
  let selection_cell c =
    with_header_column_width inst c
      (box ~accessibility_identifier:"Select" [header_cell ~start_resize ~preview ?rows ?group_key inst c]) in
  let sticky_group ~left ~layer cells =
    Ui_components.with_props
      [ Ui_components.Prop.position `sticky
      ; Ui_components.Prop.inset_left left
      ; Ui_components.Prop.z_index layer ]
      (row ~style_class:"sticky-columns"
         ~background:
           "var(--lx-gray-02)"
         cells)
  in
  let add_property =
    if Ui_services.env_publishing () then None else show_add_property inst
  in
  let free_row =
    let items =
      group_cells free
      @ (match add_property with
         | Some owner_uuid ->
             let anchor_id =
               Printf.sprintf "view-add-property-%d-%s" inst.V.id
                 (Option.value group_key ~default:"")
             in
             let add_property_button =
               Ui_components.button ~variant:`ghost ~size:`sm
                 ~accessibility_identifier:anchor_id
                 ~icon:(`app "plus") ~text:(I.t "view/new-property")
                 ~grow:1. ~main:`start ~height:32 ~padding_horizontal:8
                 ~on_press:(fun _ ->
                   with_tag_owner inst
                     ~alive:(fun () -> Ui_effect.alive scope)
                     owner_uuid
                     (fun owner_id owner_title ->
                       match Ui_services.dom_by_id anchor_id with
                       | None -> ()
                       | Some anchor ->
                         Properties_dialog.open_for_anchor_el anchor
                         { Properties_dialog.uuid = owner_uuid
                         ; uuids = []
                         ; db_id = owner_id
                         ; is_tag = true
                         ; title = owner_title
                         })) []
             in
             let header_cell =
               Ui_components.with_props
                 [ Ui_components.Prop.border_width 0
                 ; Ui_components.Prop.hover_background
                     "hsl(var(--muted) / 0.5)" ]
                 (row ~cross:`center ~style_class:"ls-table-header-cell"
                    [ add_property_button ])
             in
             [ box ~grow:1. ~min_width:add_property_width
                 ~accessibility_identifier:"add property" [ header_cell ] ]
         | None -> [])
      @ [ dnd_described "1"; dnd_live "1" ]
    in
    row ~grow:1. items
  in
  Ui_components.with_props
    [ Ui_components.Prop.position `relative
    ; Ui_components.Prop.padding_top 1
    ; Ui_components.Prop.padding_bottom 1
    ; Ui_components.Prop.z_index 11
    ; Ui_components.Prop.shadow
        "inset 0 1px 0 hsl(var(--border)), inset 0 -1px 0 hsl(var(--border))" ]
  (Ui_parts.int_prop L.MinWidth ~value:(reactive (table_min_width inst cols) (sig_of inst))
  (row ~style_class:"ls-table-header" ~cross:`center ~height:34
    ~container_relative_frame:`horizontal
    ~background:
      "var(--lx-gray-02)"
    ((match selection with
      | [] -> []
      | _ -> [ sticky_group ~left:0. ~layer:10 (List.map selection_cell selection) ])
     @ [ sticky_group ~left:selection_width ~layer:8
           (group_cells pinned @ [ dnd_described "0"; dnd_live "0" ])
       ; free_row
       (* Keep actions ahead of the body in focus order. They scroll with
          the header so narrow panes can reach its trailing actions. *)
       ; action_bar ~header_inset:selection_width inst ]))))

(* footer add-new-row (cljs: property-objects always; class-objects for
   non-private classes; all-pages/query never) *)
let add_row_control inst : t =
  let strip children =
    Ui_components.with_props
      [ Ui_components.Prop.padding_bottom 5
      ; Ui_components.Prop.shadow "inset 0 -1px 0 hsl(var(--border))" ]
      (row ~gap:4 ~cross:`center ~padding_horizontal:8 ~padding_vertical:4
         ~foreground:"muted-foreground" ~grow:1.
         (icon ~name:(Icons.name_ref "plus") ~point_size:14 [] :: children))
  in
  let trigger add =
    Ui_parts.pressable ~on_press:(fun _ -> add ())
      (strip [text ~value:(I.t "view/new") []]) in
  if Platform.desktop || (V.get inst).V.asset_class then
    trigger (fun () -> (V.ops ()).V.o_add_object inst)
  else
    let set title = V.update inst (fun s -> {s with V.new_row_title = title}) in
    let editor () = Lui_elements.scoped (fun ctx ->
      let current = V.current_view inst in
      let input_id = Printf.sprintf "view-%d-add-row-input" inst.V.id in
      let commit () =
        let s = V.get inst in
        match s.V.new_row_title with
        | Some title when current () && Ui_effect.alive ctx.Lui_ui.ui_scope ->
            let repeat = s.V.filters = [] && String.trim s.V.input = "" in
            set (if repeat then Some "" else None);
            if String.trim title <> "" then (V.ops ()).V.o_add_object ~title inst
        | _ -> ()
      in
      Ui_services.dom_subscribe_field_key ~scope:ctx.Lui_ui.ui_scope ~identifier:input_id
        (function
          | "Escape" -> set None; true
          | "Enter" -> commit (); true
          | _ -> false);
      strip [Ui_components.input ~accessibility_identifier:input_id
        ~label:(I.t "node/new") ~placeholder:(I.t "node/new")
        ~text:(reactive (fun s -> Option.value s.V.new_row_title ~default:"") (sig_of inst))
        ~autofocus:true ~grow:1. ~min_width:0 ~height:22
        ~padding_horizontal:4 ~padding_vertical:0 ~border_width:0
        ~on_input:(fun title -> set (Some title)) []]) in
    reactive ~equal:(fun a b -> Option.is_some a.V.new_row_title = Option.is_some b.V.new_row_title)
      (fun s -> match s.V.new_row_title with
        | None -> trigger (fun () -> set (Some ""))
        | Some _ -> editor ()) (sig_of inst)

let add_row_footer inst : t =
  if Ui_services.env_publishing () then Logseq_el.nothing else
  let has_add_object =
    match inst.V.kind with
    | V.KPropertyPage _ -> true
    | V.KTagPage _ -> (
        match !Runtime.current_page with
        | Some p -> p.Model.page_add_object
        | None -> false)
    | V.KAllPages | V.KQuery _ | V.KLinkedRefs | V.KUnlinkedRefs -> false
  in
  if has_add_object then
    (* The positioned strip occupies the shared table body's reserved space. *)
    Ui_components.with_props
      [ Ui_components.Prop.position `absolute
      ; Ui_components.Prop.inset_left 0.
      ; Ui_components.Prop.inset_right 0.
      ; Ui_components.Prop.inset_bottom 8. ]
      (box [add_row_control inst])
  else spacer ~key:"no-footer" []

(* cljs: shui/table > .ls-table-rows.content.overflow-x-auto
   .force-visible-scrollbar > .relative > [header; body rows] *)
let retains_flat_table inst (s : V.vstate) =
  s.V.display_type = "table" && inst.V.virtualize && V.windowed_objects inst
  && match s.V.data with
     | Wr.VFlat { rows; count; _ } ->
         virtualize_rows inst ~more:(List.length rows < count) count
     | _ -> false

let query_preview inst =
  let s = V.get inst in
  let cols = visible_columns s in
  let body = Lui_elements.scoped (fun ctx ->
    let items = Signal.constant ctx.ui_scheduler (flat_items s) in
    Virt_list.table ~initial_rows ~key_of:fst ~row_height:table_row_height ~items
      ~on_end:ignore ~render:(preview_row inst cols)
      ~render_live:(fun _ item -> reactive (preview_row inst cols) item)) in
  Ui_components.with_props
    [ Ui_components.Prop.font_size "0.875rem"
    ; Ui_components.Prop.line_height "1.25rem" ]
    (box ~min_width:0 ~inert:true
       [overlay [table_header ~preview:true inst cols]; body])

let table_frame inst =
  let previous = ref None in
  fun (frame : Lui_event_payloads.frame) ->
    if frame.width > 0. && !previous <> Some frame.width then begin
      let changed = Option.is_some !previous in
      previous := Some frame.width;
      let s = V.get inst in
      if changed && not (V.Smap.is_empty s.table_flex_widths) then
        V.set inst {s with table_flex_widths = V.Smap.empty}
    end

let table_el ?(paginate = false) inst (s : V.vstate) : t =
  let cols = visible_columns s in
  let leave _ =
    (* Moving into a picker also leaves the table's hit area. *)
    if (V.get inst).V.edited_row <> None && not (Properties_state.view_overlay_open ()) then begin
      V.update inst (fun s -> { s with V.edited_row = None });
      refresh inst
    end in
  box ~style_class:"ls-table" ~on_frame:(table_frame inst) ~grow:1. ~on_pointer_leave:leave
    [ (* .ls-table-rows font sweep migrated to props *)
      Ui_components.with_props
        [ Ui_components.Prop.font_size "0.875rem"
        ; Ui_components.Prop.line_height "1.25rem" ]
        (scroll ~orientation:`horizontal ~grow:1.
        ~style_class:"ls-table-rows content force-visible-scrollbar visible-scrollbar"
        [ box ~container_relative_frame:`horizontal
            [ Ui_components.with_props
                [ Ui_components.Prop.position `relative
                ; Ui_components.Prop.padding_bottom
                    (if inst.V.kind = V.KAllPages then 0 else table_bottom_padding) ]
                (column
                [ overlay [ table_header inst cols ]
                ; (* cljs Virtuoso mounts the rows under
                     [data-testid=virtuoso-item-list] inside two bare wrapper
                     divs; each row sits in a bare item div *)
                  box
                    [ box
                        [ box
                            ~accessibility_identifier:"virtuoso-item-list"
                            ~data_attrs:
                              [ ("data-testid", "virtuoso-item-list") ]
                            [ row_stream ~paginate ~live_rows:(retains_flat_table inst s)
                                inst cols (all_row_uuids s) ] ] ]
                ; add_row_footer inst
                ; resize_scroll_extent inst cols ]) ] ]) ]

(* cljs renders a full inner view-table per group — its own column
   header row plus the group's rows *)
let grouped_table ?(paginate = false) ~group_key inst ~rows : t =
 Lui_elements.scoped (fun _ ->
  let s = V.get inst in
  let cols = visible_columns s in
  (box ~style_class:"ls-table" ~on_frame:(table_frame inst)
    [ Ui_components.with_props
        [ Ui_components.Prop.font_size "0.875rem"
        ; Ui_components.Prop.line_height "1.25rem" ]
        (scroll ~orientation:`horizontal
        ~style_class:"ls-table-rows content force-visible-scrollbar visible-scrollbar"
        [ box ~container_relative_frame:`horizontal
            [ Ui_components.with_props
                [ Ui_components.Prop.position `relative
                ; Ui_components.Prop.padding_bottom 38 ]
                (column ~min_width:0
                [ overlay [ table_header ~rows ~group_key inst cols ]
                ; box ~accessibility_identifier:"virtuoso-item-list"
                    ~data_attrs:[ ("data-testid", "virtuoso-item-list") ]
                    [ row_stream ~paginate ~group_key inst cols rows ]
                ; resize_scroll_extent inst cols ]) ] ]
        )
    ]))

(* ---------- list + gallery ---------- *)

(* same .ls-block[blockid] contract as row_el: the context-menu, block
   picker and dnd readers resolve list rows by blockid/data-id *)
(* cljs list-view rows are full block-container renders — the same
   shell as linked-reference rows (bullet/control, title with resolved
   refs, tag chips, positioned pills + properties panel, children).
   The row's preview W.t decodes through the standard block decoder;
   property/pill areas self-resolve live by uuid. *)
let list_row_scope inst uuid = inst.V.collapse_scope ^ ":" ^ uuid

let list_row_el inst ~row_uuid ~blk : t =
  let b =
    match Hashtbl.find_opt (V.get inst).V.list_models row_uuid with
    | Some model -> model
    | None -> Decode.block_of_wire blk
  in
  let b =
    match b.Model.block_uuid with
    | Some _ -> b
    | None -> { b with Model.block_uuid = Some row_uuid }
  in
  (* Generic list rows must use the same embed projection as page
     outlines. Without it a synthetic :block/link row keeps its empty
     host title even after its target tree has been hydrated. *)
  let scope = list_row_scope inst row_uuid in
  let b = Editor_state.rendered_block_tree ~scope (Decode.mark_default_collapsed b) in
  let persist_collapse =
    match inst.V.kind with
    | V.KLinkedRefs | V.KUnlinkedRefs -> false
    | _ -> true
  in
  let b = if not persist_collapse && b.Model.block_is_page && b.Model.block_original = None then
      { b with Model.block_children = [] } else b in
  let b = if persist_collapse then b else
    let limit = match Settings_state.config_get "ref/default-open-blocks-level" with
      | Some (W.Int n) -> n | None -> 2
      | Some _ -> invalid_arg "Reference open depth must be an integer" in
    let rec with_depth level (b : Model.block) =
      { b with Model.block_default_collapsed =
          b.block_default_collapsed || (level >= limit && b.block_children <> [])
      ; block_children = List.map (with_depth (level + 1)) b.block_children } in
    with_depth 1 b in
  let highlight =
    match inst.V.kind, (Runtime.model ()).Model.route_page with
    | V.KUnlinkedRefs, Some page when String.trim page.Model.page_title <> "" ->
        Some page.Model.page_title
    | _ -> None
  in
  !Render_state.block_row_static ?highlight
    ~collapse_scope:scope ~persist_collapse b

let row_title s u =
  match Hashtbl.find_opt s.V.blocks u with
  | Some b -> (
      match W.get b "block/title" with
      | Some t_ -> Wr.prop_text t_
      | None -> "")
  | None -> ""

let breadcrumb_blocks ~refs ancestors =
  let display = Title_refs.breadcrumb_display ~refs in
  List.map (fun ancestor ->
    let block = Decode.block_of_wire ancestor in
    { block with Model.block_title = display block.Model.block_title }) ancestors

let result_breadcrumb_row ?(static = false) blocks : t =
  let crumb ~label uuid children =
    let children = match label with
      | None -> children
      | Some title ->
          let title = String.map (function '\n' | '\r' -> ' ' | c -> c) title in
          [text ~min_width:0 ~truncate:true ~value:title []] in
    Ui_components.with_props [Ui_components.Prop.overflow `hidden]
      (if static then
         (* A configured query keeps the main journal in place. *)
         box ~min_width:0 ~max_width:224 ~shrink:1. children
       else
         link ~url:("#/page/" ^ uuid) ~target:`self_
           ~min_width:0 ~max_width:224
           ~foreground:"var(--ls-primary-text-color)" children)
  in
  let segment_icon name =
    Ui_components.with_props [Ui_components.Prop.opacity 0.7]
      (icon ~name:(Icons.name_ref name) ~point_size:12 [])
  in
  let block_crumb (b : Model.block) =
    let uuid = Option.get b.block_uuid in
    if List.exists (fun t -> List.mem t b.block_tag_idents)
         ["logseq.class/Query"; "logseq.class/Cards"]
    then crumb ~label:None uuid [segment_icon "search"]
    else if String.trim b.block_title = "" then
      crumb ~label:None uuid [segment_icon "point-filled"]
    else crumb ~label:(Some b.block_title) uuid []
  in
  let crumbs = List.map block_crumb blocks in
  if crumbs = [] then Logseq_el.nothing else
  let separator =
    Ui_components.with_props [Ui_components.Prop.opacity 0.5] (text ~value:"/" [])
  in
  Ui_components.with_props
    [Ui_components.Prop.font_size "14px"; Ui_components.Prop.opacity 0.7;
     Ui_components.Prop.hover_opacity 1.]
    (row ~min_width:0 ~margin_left:16 ~margin_top:8 ~gap:4 ~cross:`center ~min_height:21
      (List.concat (List.mapi (fun i el -> if i = 0 then [el] else [separator; el]) crumbs)))

(* ---------- foldable groups ---------- *)

let ref_view inst =
  match inst.V.kind with
  | V.KLinkedRefs | V.KUnlinkedRefs -> true
  | _ -> false

let foldable inst ~key ~title ~(body : t) : t =
 Lui_elements.scoped (fun ctx ->
  let hovered = Signal.state ctx.Lui_ui.ui_scheduler false in
  let collapsed_sig =
    Logseq_el.own ctx
      (Signal.map
         (fun (s : V.vstate) -> V.Sset.mem key s.V.collapsed_groups)
         (Signal.value (inst.V.st)))
  in
  let render_content =
    Signal.state ctx.Lui_ui.ui_scheduler
      (not (V.Sset.mem key (V.get inst).V.collapsed_groups))
  in
  let collapse_timer = ref None in
  let clear_collapse_timer () =
    match !collapse_timer with
    | Some id ->
        Ui_services.timers_clear_timeout id;
        collapse_timer := None
    | None -> ()
  in
  Signal.on_dispose ctx.Lui_ui.ui_scope clear_collapse_timer;
  let sync_render_content collapsed =
    clear_collapse_timer ();
    if not collapsed then Signal.set render_content true
    else if Ui_services.env_css_animations () then
      collapse_timer :=
        Some
          (Ui_services.timers_timeout
             (fun () ->
               collapse_timer := None;
               Signal.set render_content false;
               Runtime.flush ())
             200)
    else begin
      Signal.set render_content false;
      Runtime.flush ()
    end
  in
  ignore
    (Signal.own ctx.Lui_ui.ui_scope
       (Signal.subscribe ~emit_initial:false collapsed_sig sync_render_content));
  (column ~grow:1.
    [ row ~style_class:"ls-foldable-title content"
        ~on_pointer_enter:(fun _ -> Signal.set hovered true; Runtime.flush ())
        ~on_pointer_leave:(fun _ -> Signal.set hovered false; Runtime.flush ())
        [ row ~grow:1. ~min_width:0 ~style_class:"foldable-title"
            [ (* grow so .ls-view-head's justify-content:space-between
                 has room — cljs .foldable-title > * stretches *)
              row ~grow:1. ~min_width:0 ~cross:`center ~gap:4
                ~style_class:"ls-foldable-header"
                [ Ui_parts.pressable
                    ~on_press:(fun _ ->
                      V.update inst (fun s ->
                          { s with
                            V.collapsed_groups =
                              (if V.Sset.mem key s.V.collapsed_groups
                               then V.Sset.remove key s.V.collapsed_groups
                               else V.Sset.add key s.V.collapsed_groups)
                          }))
                    (* cljs foldable-title: .control-hide until title
                       hover / collapsed (.control-show). Opacity-0 hid
                       the caret so linked-refs looked fold-less. *)
                    (Ui_components.with_props
                       [ Ui_components.Prop.cursor `pointer
                       ; Ui_components.Prop.opacity 0.5
                       ; Ui_components.Prop.hover_opacity 1. ]
                       (Ui_components.foldable_control ~retain_scroll_position:(ref_view inst)
                          [ Ui_parts.class_signal
                              (Logseq_el.own ctx
                                 (Signal.map2
                                    (fun h c ->
                                      if h || c then "control-show cursor-pointer"
                                      else "control-hide")
                                    (Signal.value hovered) collapsed_sig))
                              (fun cls -> cls)
                              (box ~key:"ch"
                                 [ icon ~key:"caret" ~point_size:16
                                     ~name:
                                       (reactive
                                          (fun c ->
                                            `app
                                              (if c then "rotating-arrow"
                                               else "rotating-arrow-down"))
                                          collapsed_sig)
                                     [] ]) ]))
                ; title ] ]
        ]
    ; Ui_parts.class_signal collapsed_sig
        (fun c ->
          "ls-foldable-content" ^ if c then " is-collapsed" else "")
        (box ~key:"content" ~grow:1.
           ~transition:"grid-template-rows 0.2s ease-in-out"
           [ box ~style_class:"ls-foldable-content-inner" ~grow:1.
               ~transition:
                 "opacity 0.2s ease-in-out, transform 0.2s ease-in-out"
               [ if_ ~test:(Signal.value render_content) body ] ]) ]))

(* the worker encodes a nil group value as {:kind :empty} *)
let empty_group_value gv =
  match gv with
  | W.Nil -> true
  | W.Map _ -> W.get gv "kind" = Some (W.Keyword "empty")
  | _ -> false

let group_title s gv =
  let missing_group () =
    let ident = Option.value s.V.group_by ~default:"" in
    let title =
      match List.find_opt (fun c -> c.V.c_id = ident) s.V.columns with
      | Some c when c.V.c_name <> "" -> c.V.c_name
      | _ -> ident
    in
    I.no_group_value title
  in
  let gv = if empty_group_value gv then W.Nil else gv in
  match Wr.group_value_uuid gv with
  | Some uuid ->
      let title =
        match Hashtbl.find_opt s.V.blocks uuid with
        | Some block -> Properties_data.ref_title block
        | None -> Option.value (Hashtbl.find_opt s.V.ref_titles uuid) ~default:""
      in
      if title = "" then missing_group () else title
  | None -> (
      match gv with
      | W.Map _ -> (
          match W.get gv "kind" with
          | Some (W.Keyword "scalar") -> (
              match W.get gv "value" with
              | Some ((W.Int64 _ | W.Float _) as value) -> Properties_data.value_display value
              | Some value -> Wr.prop_text value
              | None -> missing_group ())
          | _ -> (
              match Wr.ref_title gv with
              | Some t when t <> "" -> t
              | _ -> missing_group ()))
      | W.Nil ->
          if V.effective_group_by s = Some "block/page" then (I.t "view.table/pages")
          else missing_group ()
      | v -> Wr.prop_text v)

let table_group_heading inst s gv : t =
 Lui_elements.custom (fun ctx parent ->
  let title = group_title s gv in
  let heading = match Wr.group_value_uuid gv with
    | Some uuid when V.effective_group_by s = Some "block/page"
                     && (Hashtbl.mem s.V.blocks uuid || Hashtbl.mem s.V.ref_titles uuid) ->
        Render_inline.page_link ~tag:false ~label:(Render_inline.Ref_label_plain title)
          ~preview:(inst.V.kind = V.KLinkedRefs)
          ~uuid_sig:(Signal.constant ctx.Lui_ui.ui_scheduler uuid) title
    | Some uuid ->
        (match Option.bind (Hashtbl.find_opt s.V.blocks uuid) Node_icon.own with
         | Some icon -> row ~cross:`center ~gap:4 ~min_width:0
             [ Node_icon_view.el ~size:18. icon; text ~value:title ~min_width:0 [] ]
         | None -> text ~value:title [])
    | None -> text ~value:title [] in
  Lui_elements.mount ctx ?parent heading)

(* ---------- body dispatch ---------- *)

(* Mount only the materialized prefix. The header reads the unwindowed
   vstate, so the count stays the full decoded total. *)
let windowed inst (s : V.vstate) =
  if ref_view inst then
    { s with V.data = Wr.slice_view_data s.V.data s.V.fetch_limit }
  else s

(* Decoded rows are a prefix when the worker windowed the query.
   [items_count] is the index total in that case. *)
let ref_total (s : V.vstate) =
  let decoded = Wr.row_count s.V.data in
  if s.V.items_count > decoded then s.V.items_count else decoded

let more_ref_rows inst (s : V.vstate) =
  ref_view inst && s.V.fetch_limit > 0 && s.V.fetch_limit < ref_total s

let more_view_rows inst (s : V.vstate) =
  more_ref_rows inst s || V.more_object_rows inst s.V.data

(* rows for the list display: same (uuid, blk) stream, ls-block markup.
   [~paginate] is set only on the tail list of a reference window so
   earlier groups, whose bottoms sit inside the viewport, do not each
   fire virt-end and walk the rest of the result. *)
let list_stream ?(paginate = false) ?list_row_prefix inst uuids : t =
 Lui_elements.custom (fun ctx parent ->
  let items_sig =
    Logseq_el.own ctx
      (Signal.map
         (fun (s : V.vstate) -> List.map (row_item_of s) uuids)
         (Signal.value (inst.V.st)))
  in
  let items = Signal.get items_sig in
  let render (uuid, blk) =
    let block = list_row_el inst ~row_uuid:uuid ~blk in
    match list_row_prefix with
    | Some prefix -> column ~min_width:0 [prefix uuid; block]
    | None -> block
  in
  let more_rows =
    paginate
    ||
    match (V.get inst).V.data with
    | Wr.VFlat { count; _ } -> List.length items < count
    | _ -> false
  in
  if virtualize_rows inst ~more:more_rows (List.length items)
  then
    Lui_elements.mount ctx ?parent (Virt_list.list ~initial_rows ~key_of:fst
      ~data_sig:(fun dctx ->
        Some
          (Signal.map
             (fun (s : V.vstate) ->
               Array.of_list (List.map (row_item_of s) uuids))
             (Signal.value (inst.V.st))
           |> Signal.own_signal dctx.Lui_ui.ui_scope))
      ~on_end:(fun () -> (V.ops ()).V.o_load_more inst)
      ~prepaint:true ~render
      (Array.of_list items))
  else
    Lui_elements.mount ctx ?parent (keyed ~source:items_sig ~key:keyed_row_key ~cmp:String.compare
      ~mount:(fun item_sig -> render (Signal.get item_sig))))

(* Reference rows are full block trees. Laying every fetched row out in
   one flex pass is what made Hub's first screen take ~9s. A virtual-list
   keeps every fetched row in the store (the header count stays exact)
   but the host only builds flex trees for the visible window. *)
let ref_vlist inst ~paginate ~item_extent (rows : t list) : t =
 Lui_elements.custom (fun ctx parent ->
  let attrs =
    ("style", "border-top:1px solid hsl(var(--border));padding-top:8px") ::
    (if paginate then ["data-virt-count", string_of_int (List.length rows)] else []) in
  let node =
    Lui_elements.mount ctx ?parent (if inst.V.virtualize then
       virtual_list ~key:"ref-window" ~grow:1. ~gap:4 ~item_extent
         ~overscan:1 ~data_attrs:attrs rows
     else column ~key:"ref-window" ~grow:1. ~gap:4 ~data_attrs:attrs rows)
  in
  if paginate && inst.V.virtualize then
    Platform.register_dom_handler node ~events:"virt-end" (fun _ _ ->
        (V.ops ()).V.o_load_more inst);
  node)

let grouped_ref_height = 44
let flat_ref_height = 36

let block_line inst (s : V.vstate) u : t =
  match Hashtbl.find_opt s.V.blocks u with
  | Some blk ->
      let wrap child = box ~margin_left:(-8) [child] in
      let render () = list_row_el inst ~row_uuid:u ~blk in
      (* The projected footer shares its parent's viewport. Keep the row
         wrapper in place and defer decoding the reference until prepaint. *)
      if inst.V.kind = V.KLinkedRefs && not inst.V.virtualize then
        let estimate = match s.V.data with
          | Wr.VGrouped _ | Wr.VGroupedList _ -> grouped_ref_height
          | _ -> flat_ref_height in
        Virt_list.deferred_row ~scope:(list_row_scope inst u) ~estimate ~wrap render
      else wrap (render ())
  | None -> box ~key:("miss-" ^ u) []

let pending_breadcrumbs : (string * (W.t * (W.t option -> unit))) list ref = ref []
let breadcrumb_flush_scheduled = ref false

let flush_pending_breadcrumbs () =
  breadcrumb_flush_scheduled := false;
  let queued = List.rev !pending_breadcrumbs in
  pending_breadcrumbs := [];
  let by_repo = Hashtbl.create 2 in
  List.iter
    (fun (repo, item) ->
      let prev = Option.value (Hashtbl.find_opt by_repo repo) ~default:[] in
      Hashtbl.replace by_repo repo (item :: prev))
    queued;
  Hashtbl.iter
    (fun repo items ->
      let grouped = Hashtbl.create 16 in
      let order = ref [] in
      List.iter
        (fun (key, deliver) ->
          match Hashtbl.find_opt grouped key with
          | Some delivers -> Hashtbl.replace grouped key (deliver :: delivers)
          | None ->
              Hashtbl.add grouped key [ deliver ];
              order := key :: !order)
        items;
      let unique_keys = List.rev !order in
      let rec send_batches = function
        | [] -> ()
        | rest ->
            let keys = List.take 25 rest in
            let tail = List.drop 25 rest in
            Views_db.snapshots ~repo keys ~f:(fun snap ->
              List.iter (fun key ->
                let value = Views_db.snapshot_value snap key in
                match Hashtbl.find_opt grouped key with
                | Some delivers -> List.iter (fun deliver -> deliver value) (List.rev delivers)
                | None -> ()) keys);
            send_batches tail
      in
      send_batches unique_keys)
    by_repo

let queue_breadcrumb_snapshot key deliver =
  let repo = Runtime.repo () in
  pending_breadcrumbs := (repo, (key, deliver)) :: !pending_breadcrumbs;
  if not !breadcrumb_flush_scheduled then begin
    breadcrumb_flush_scheduled := true;
    ignore (Ui_task.bind (Ui_task.resolve ()) (fun () ->
      flush_pending_breadcrumbs ();
      Ui_task.resolve ()))
  end

let group_breadcrumb inst uuid : t =
 Lui_elements.scoped (fun ctx ->
  let parents = Signal.state ctx.Lui_ui.ui_scheduler [] in
  let current = V.current_view inst in
  let alive () = current () && not (Signal.scope_is_disposed ctx.Lui_ui.ui_scope) in
  let key = W.Array [W.kw "block-breadcrumb"; W.Uuid uuid; W.Int 1000] in
  queue_breadcrumb_snapshot key (fun value ->
    if alive () then
      Option.iter (fun breadcrumb ->
        let blocks = Option.fold ~none:[] ~some:W.elems (W.get breadcrumb "ancestors")
          |> breadcrumb_blocks ~refs:(W.get breadcrumb "ref-titles") in
        (* The group header already names the owning page. *)
        Signal.set parents
          (match blocks with
           | root :: rest when root.Model.block_is_page -> rest
           | _ -> blocks);
        Ui_services.request_flush ()) value);
  reactive (fun blocks -> result_breadcrumb_row blocks) (Signal.value parents))

let reference_group_breadcrumb (s : V.vstate) uuid =
  let parents = match Hashtbl.find_opt s.V.blocks uuid with
    | Some block ->
        let refs = W.get block "block.temp/breadcrumb-ref-titles" in
        Option.fold ~none:[] ~some:(fun value -> breadcrumb_blocks ~refs (W.elems value))
          (W.get block "block.temp/reference-breadcrumb")
    | None -> []
  in
  result_breadcrumb_row
    (match parents with page :: rest when page.Model.block_is_page -> rest | _ -> parents)

let ref_header inst ~key ~first ~title : t =
 Lui_elements.scoped (fun ctx ->
  let collapsed = Logseq_el.own ctx
    (Signal.map (fun s -> V.Sset.mem key s.V.collapsed_groups) (Signal.value inst.V.st)) in
  let hovered = Signal.state ctx.Lui_ui.ui_scheduler false in
  (row ~key:("h-" ^ key) ~cross:`center ~gap:4
    ~margin_top:(if first then 0 else 4)
    ~on_pointer_enter:(fun _ -> Signal.set hovered true; Runtime.flush ())
    ~on_pointer_leave:(fun _ -> Signal.set hovered false; Runtime.flush ())
    ~style_class:"ls-foldable-header"
    [ Ui_parts.pressable
        ~on_press:(fun _ ->
          V.update inst (fun st ->
              { st with
                V.collapsed_groups =
                  (if V.Sset.mem key st.V.collapsed_groups then
                     V.Sset.remove key st.V.collapsed_groups
                   else V.Sset.add key st.V.collapsed_groups)
              }))
        (Ui_components.with_props
           [ Ui_components.Prop.cursor `pointer
           ; Ui_components.Prop.hover_opacity 1. ]
           (Ui_parts.float_prop L.Opacity
              ~value:(reactive (fun h c -> if h || c then 0.4 else 0.) (Signal.value hovered) collapsed)
              (Ui_components.foldable_control ~retain_scroll_position:true
                 [icon ~name:(reactive (fun c ->
                    `app (if c then "rotating-arrow" else "rotating-arrow-down")) collapsed)
                    ~point_size:16 []])))
    ; title ]))

(* One virtual row per header and per block, so a collapsed group drops
   its blocks and an off-screen group is not laid out. *)
let ref_group_body inst key s rows =
  if inst.V.virtualize then
    if V.Sset.mem key s.V.collapsed_groups then [] else rows ()
  else
    [if_ ~test:(reactive (fun state -> not (V.Sset.mem key state.V.collapsed_groups))
                  (Signal.value inst.V.st))
       (column ~key:("ref-body-" ^ key) ~gap:4 (rows ()))]

let ref_grouped_lines inst (s : V.vstate) (gs : Wr.vrow_group list) : t list =
  List.concat
    (List.mapi
       (fun i g ->
         let key = "g" ^ string_of_int i in
         let header =
           ref_header inst ~key ~first:(i = 0)
             ~title:(table_group_heading inst s g.Wr.gv)
         in
         header :: ref_group_body inst key s (fun () -> List.map (block_line inst s) g.Wr.grows))
       gs)

let ref_grouped_list_lines inst (s : V.vstate)
    (gs : Wr.vrow_group_list list) : t list =
  List.concat (List.mapi (fun i g ->
    let key = "g" ^ string_of_int i in
    let title = group_title s g.Wr.glv in
    let header = ref_header inst ~key ~first:(i = 0)
        ~title:(if empty_group_value g.Wr.glv then
          text ~font_size:"14px" ~foreground:"hsl(var(--muted-foreground))" ~value:title []
        else table_group_heading inst s g.Wr.glv) in
    header :: ref_group_body inst key s (fun () -> List.concat_map
      (fun (uuid, rows) -> reference_group_breadcrumb s uuid :: List.map (block_line inst s) rows)
      g.Wr.glparts)) gs)

(* Group boundaries are rows of the same viewport as the blocks. Creating
   one list per group would eagerly fetch every breadcrumb and preview. *)
let virtual_rows ~initial ~on_end rows =
  let data = Array.of_list rows in
  Virt_list.list ~key_of:(fun (key, _, _) -> key) ~initial_rows:initial
    ~estimate_size:(fun i -> let _, size, _ = data.(i) in size)
    ~prepaint:true
    ~on_end ~render:(fun (_, _, render) -> render ()) data

let grouped_list ?list_row_prefix inst (s : V.vstate) groups =
  let group i (value, parts) =
    let key = "g" ^ string_of_int i in
    let header () =
      ref_header inst ~key ~first:(i = 0) ~title:(table_group_heading inst s value) in
    let part j (parent, rows) =
      let prefix = key ^ "-" ^ string_of_int j ^ "-" in
      let block uuid =
        prefix ^ uuid, (if s.V.asset_class then 280. else 44.),
        (fun () ->
          let block = block_line inst s uuid in
          match list_row_prefix with
          | None -> block
          | Some render -> column ~min_width:0 [render uuid; block]) in
      let blocks = List.map block rows in
      match parent with
      | None -> blocks
      | Some uuid -> (prefix ^ "breadcrumb", 24.,
                        fun () -> group_breadcrumb inst uuid) :: blocks
    in
    (key, 44., header) :: (if V.Sset.mem key s.V.collapsed_groups then [] else List.concat (List.mapi part parts))
  in
  virtual_rows ~initial:8
    ~on_end:(fun () -> if more_view_rows inst s then (V.ops ()).V.o_load_more inst)
    (List.concat (List.mapi group groups))

let render_list ?list_row_prefix inst s : t =
  let more = more_ref_rows inst s in
  let s = windowed inst s in
  let virtualize_groups () = virtualize_rows inst ~more (Wr.row_count s.V.data) in
  match s.V.data with
  | Wr.VGrouped gs when ref_view inst ->
      ref_vlist inst ~paginate:more ~item_extent:(float grouped_ref_height)
        (ref_grouped_lines inst s gs)
  | Wr.VGrouped gs when virtualize_groups () ->
      grouped_list ?list_row_prefix inst s
        (List.map (fun g -> g.Wr.gv, [None, g.Wr.grows]) gs)
  | Wr.VGrouped gs ->
      (* cljs grouped list: .flex.flex-col.border-t.pt-2.gap-2 wrapper +
         .group-list-view; each group body sits in div.-ml-2 (list rows
         hang 8px left of the group title). virt-end rides the last
         group only — every earlier group's tail is inside the viewport
         and would otherwise page through the whole result. *)
      let last = List.length gs - 1 in
      column ~gap:8
        ~data_attrs:[ ("style", "border-top:1px solid hsl(var(--border));padding-top:8px") ]
        (List.mapi
           (fun i g ->
             foldable inst ~key:("g" ^ string_of_int i)
               ~title:(table_group_heading inst s g.Wr.gv)
               ~body:
                 (box ~margin_left:(-8)
                    [ list_stream ?list_row_prefix ~paginate:(more && i = last) inst g.Wr.grows ]))
           gs)
  | Wr.VGroupedList gs when ref_view inst ->
      ref_vlist inst ~paginate:more ~item_extent:(float grouped_ref_height)
        (ref_grouped_list_lines inst s gs)
  | Wr.VGroupedList gs when virtualize_groups () ->
      grouped_list ?list_row_prefix inst s
        (List.map (fun g -> g.Wr.glv,
          List.map (fun (uuid, rows) -> Some uuid, rows) g.Wr.glparts) gs)
  | Wr.VGroupedList gs ->
      let last_i = List.length gs - 1 in
      column ~gap:8
        ~data_attrs:[ ("style", "border-top:1px solid hsl(var(--border));padding-top:8px") ]
        (List.mapi
           (fun i g ->
             let last_j = List.length g.Wr.glparts - 1 in
             foldable inst ~key:("g" ^ string_of_int i)
               ~title:
                 (table_group_heading inst s g.Wr.glv)
               ~body:
                 (column ~margin_left:(-8)
                    (List.mapi
                       (fun j (buuid, rows) ->
                         column ~key:buuid
                           [group_breadcrumb inst buuid;
                            list_stream ?list_row_prefix
                              ~paginate:(more && i = last_i && j = last_j)
                              inst rows])
                       g.Wr.glparts)))
           gs)
  | _ when ref_view inst ->
      ref_vlist inst ~paginate:more ~item_extent:(float flat_ref_height)
        (List.map (block_line inst s) (all_row_uuids s))
  | _ -> list_stream ?list_row_prefix ~paginate:more inst (all_row_uuids s)

let gallery_configuration inst (s : V.vstate) =
  let cover_columns = List.filter
    (fun c -> List.mem c.V.c_type ["asset"; "url"]) s.V.columns in
  let cover = Wr.gallery_asset_ident ~asset_class:s.V.asset_class
    ~infer:(List.mem inst.V.feature ["class-objects"; "query-result"])
    ~cover_idents:(List.map (fun c -> c.V.c_id) cover_columns) s.V.view_ent in
  let display = Wr.gallery_display_idents
    ~column_idents:(List.map (fun c -> c.V.c_id) s.V.columns)
    ~asset_ident:cover s.V.view_ent in
  cover, display

let gallery_remote_url value =
  let values = match value with W.Array values | W.Set values -> values | _ -> [value] in
  List.find_map (fun value ->
    let url = String.trim (Properties_data.value_display value) in
    if Str_util.starts_with url "https://" || Str_util.starts_with url "http://"
    then Some url else None) values

let gallery_asset_cover inst ~width ~height ~captioned value : t =
 Lui_elements.custom (fun context parent ->
  let preview entity =
    let width, height =
      match W.map_get_string entity "logseq.property.asset/type" with
      | Some ext when Asset_dom.is_image ext ->
          Wr.gallery_image_dimensions ~width ~height
            ~natural_width:(W.map_get_int entity "logseq.property.asset/width")
            ~natural_height:(W.map_get_int entity "logseq.property.asset/height")
      | _ -> width, height in
    Asset_dom.gallery_cover ~captioned ~width ~height entity in
  let candidates = match value with W.Array xs | W.Set xs -> xs | _ -> [value] in
  let asset = List.find_opt (fun value -> Wr.ref_uuid value <> None) candidates in
  match asset with
  | None -> Lui_elements.mount context ?parent (spacer [])
  | Some entity when W.get entity "logseq.property.asset/type" <> None ->
      Lui_elements.mount context ?parent (preview entity)
  | Some entity ->
      let uuid = Option.get (Wr.ref_uuid entity) in
      let resolved = Signal.state context.Lui_ui.ui_scheduler W.Nil in
      let generation = !(inst.V.data_gen) in
      let revision = (Runtime.model ()).Model.context_revision in
      let repo = Runtime.repo () and view = (V.get inst).V.view_uuid in
      let live = ref true in
      Signal.on_dispose context.Lui_ui.ui_scope (fun () -> live := false);
      Views_db.get_blocks [uuid] ~metadata:true (fun entities ->
        if !live && Runtime.repo () = repo && V.fetch_fresh inst generation &&
           (Runtime.model ()).Model.context_revision = revision &&
           (V.get inst).V.view_uuid = view then
          match List.find_opt (fun entity -> Wr.ref_uuid entity = Some uuid) entities with
          | Some entity -> Runtime.signal_set resolved entity
          | None -> ());
      Lui_elements.mount context ?parent
        (column ~width ~height ~main:`end_ ~cross:`center
           [reactive preview (Signal.value resolved)]))

let gallery_card ?rows inst ~width:card_width ~height ~config:(s, (cover, display)) (row_uuid, blk) : t =
 Lui_elements.scoped (fun context ->
  let clip = Ui_components.with_props [Ui_components.Prop.overflow `hidden] in
  let first_line value = String.trim value |> String.split_on_char '\n' |> List.hd in
  let caption = Wr.prop_text (cell_value blk (title_column ())) in
  let title = first_line caption in
  let open_node () =
    Runtime.mark_nav ();
    Platform.set_location_hash ("#/page/" ^ Ui_services.uri_encode_component row_uuid)
  in
  let hovered = Signal.state context.Lui_ui.ui_scheduler false in
  let set_hover on = Signal.set hovered on; Runtime.flush () in
  let selected (s : V.vstate) = V.table_row_selected s row_uuid in
  let width = max 1 (card_width - 2) in
  let show_title = List.mem "block/title" display in
  let title_text lines =
    text ~font_size:"14px" ~font_weight:500 ~line_height:"20px"
      ~style_class:"ls-gallery-card-title" ~white_space:`normal ~line_clamp:lines
      ~min_width:0 ~overflow:`hidden ~text_overflow:`ellipsis
      ~value:(reactive first_line (Editor_state.title_signal context (Some row_uuid) caption)) [] in
  let properties = List.filter_map (fun ident ->
    if ident = "block/title" then None else
    match List.find_opt (fun c -> c.V.c_id = ident) s.V.columns with
    | Some c when cell_value blk c <> W.Nil ->
        Some (clip @@ row ~height:24 ~shrink:0. ~min_width:0 ~cross:`center ~gap:6
          ~style_class:"ls-gallery-card-property"
          [ text ~value:c.c_name ~font_size:"12px" ~width:(min 80 (width / 3))
              ~foreground:"hsl(var(--muted-foreground))" ~white_space:`nowrap
              ~overflow:`hidden ~text_overflow:`ellipsis []
          ; clip @@ column ~min_width:0 ~grow:1.
              [Ui_components.with_props [Ui_components.Prop.font_size "0.875rem"]
                 (cell_content inst ~row_uuid ~blk c)] ])
    | _ -> None) display in
  let open_button ~height children =
    let data_attrs =
      match W.map_get_string blk "logseq.property.asset/type" with
      | Some "pdf" -> ["data-lp-ref", row_uuid]
      | _ -> []
    in
    Ui_components.button ~data_attrs ~variant:`ghost ~text:""
      ~label:(I.t1 "ui/open-named" title) ~tooltip:"" ~main:`start
      ~width ~height ~min_height:0 ~padding:0 ~on_press:open_node children in
  let fields_height = 24 * List.length properties in
  let fields available =
    let content = column ~padding_horizontal:12 ~min_width:0 properties in
    if fields_height <= available then content
    else scroll ~orientation:`vertical ~height:available ~min_width:0 [content] in
  let media_space = height - 2 - 16 - (if show_title then 28 else 0) in
  let media_height = max 32 (media_space - fields_height) in
  let media = match cover with
    | Some ident ->
        (match List.find_opt (fun c -> c.V.c_id = ident && c.V.c_type = "url") s.V.columns with
         | Some column ->
             (match gallery_remote_url (cell_value blk column) with
              | Some url ->
                  [open_button ~height:media_height
                     [Ui_components.with_props [Ui_components.Prop.image_fit `fit]
                        (image ~url ~alt:"" ~width ~height:media_height
                           ~loading:`lazy_ ~referrer_policy:`no_referrer [])]]
              | None -> [])
         | None ->
             let value = if ident = "block/uuid" then blk
               else match List.find_opt (fun c -> c.V.c_id = ident) s.V.columns with
                 | Some column -> cell_value blk column
                 | None -> W.Nil in
             let captioned = ident = "block/uuid" && title <> "" && show_title in
             if value = W.Nil then [] else
             [gallery_asset_cover inst ~width ~height:media_height ~captioned value])
    | None -> [] in
  let select =
    Ui_components.with_props
      [ Ui_components.Prop.position `absolute
      ; Ui_components.Prop.inset_top 6.
      ; Ui_components.Prop.inset_right 6. ]
      (box ~width:32 ~height:32
         [Ui_components.with_props [ Ui_components.Prop.cursor `pointer ]
            (row ~cross:`center ~main:`center ~width:32 ~height:32 ~min_width:0
               ~data_attrs:["data-table-row-select","true"]
               [select_cell ~hovered:(Signal.value hovered) ?rows inst ~row_uuid ~blk])]) in
  let content =
    if media = [] then
      let updated = updated_column () in
      let date = fmt_cell_value updated (cell_value blk updated) in
      let time =
        if properties <> [] || date = "" then [] else
          [row ~cross:`center ~gap:5 ~foreground:"hsl(var(--muted-foreground))" ~min_width:0
             [icon ~name:(`app "clock") ~point_size:13 []
             ; text ~value:date ~font_size:"12px" ~font_weight:400 ~white_space:`nowrap
                 ~overflow:`hidden ~text_overflow:`ellipsis []]] in
      let inset = if properties = [] then 0 else 10 in
      let top = max 40 (height - 2 - inset - fields_height) in
      let heading = if show_title then [title_text (if top >= 60 then 2 else 1)] else
        [icon ~name:(`app "arrow-up-right") ~point_size:15
           ~foreground:"hsl(var(--muted-foreground))" []] in
      [open_button ~height:top
         [clip @@ column ~grow:1. ~min_width:0 ~gap:6 ~padding_horizontal:12
            ~main:`space_between ~height:(top - 20)
            (column ~margin_right:24 ~min_width:0 heading :: time)]
      ; fields (height - 2 - inset - top)]
    else
      [clip @@ column ~height:media_height ~main:`center ~cross:`center
         ~background:"var(--lx-gray-02)" ~min_width:0 media
      ; spacer ~height:6 []
      ; (if show_title then
           open_button ~height:28 [column ~grow:1. ~min_width:0 ~padding_horizontal:12 [title_text 1]]
         else D.nothing)
      ; fields (media_space - media_height)] in
  Ui_parts.string_prop L.BorderColorValue
    ~value:(reactive (fun s -> if selected s then "hsl(var(--primary))"
      else "hsl(var(--border))") (sig_of inst))
  (Ui_parts.string_prop L.StyleClass
    ~value:(reactive (fun s -> "ls-card-item content" ^
      if selected s then " is-selected" else "") (sig_of inst))
  (Ui_components.with_props
    [ Ui_components.Prop.overflow `hidden
    ; Ui_components.Prop.position `relative
    ; Ui_components.Prop.hover_border
        "hsl(var(--muted-foreground))" ]
  (column ~key:row_uuid ~accessibility_identifier:("gallery-card-" ^ row_uuid)
    ~corner_radius:10 ~border_width:1 ~width:card_width ~height ~shrink:0.
    ~background:"var(--lx-gray-01)"
    ~on_pointer_enter:(fun _ -> set_hover true)
    ~on_pointer_leave:(fun _ -> set_hover false)
    (content @ [select])))))

let custom_gallery_size (s : V.vstate) =
  Option.bind s.V.view_ent (fun v -> v.Wr.vgallery_size) = Some "custom"

let gallery_dimensions (s : V.vstate) config =
  let width, height = Wr.gallery_dimensions s.V.view_ent in
  match config with
  | None, display when not (custom_gallery_size s) ->
      let count = List.length (List.filter ((<>) "block/title") display) in
      width, (if count = 0 then 92 else 72 + 24 * count)
  | _ -> width, height

(* Virtualize complete rows sized to the pane that owns this view. *)
let render_gallery inst (s : V.vstate) : t =
 Lui_elements.scoped (fun ctx ->
  let config = gallery_configuration inst s in
  let card_width, card_height = gallery_dimensions s config in
  let custom = custom_gallery_size s in
  let row_gap = Wr.gallery_row_gap in
  let gallery_width = inst.V.gallery_width in
  let layout = Logseq_el.own ctx (Signal.map
    (fun width ->
       let n = Wr.gallery_columns ~width ~card_width in
       let fitted = (width - (n - 1) * Wr.gallery_column_gap) / n in
       n, if custom then min card_width fitted else fitted)
    (Signal.value gallery_width)) in
  let pending_width = ref None in
  let measure (frame : Lui_event_payloads.frame) =
    if frame.width > 0. then begin
      let width = int_of_float frame.width in
      match !pending_width with
      | Some _ -> pending_width := Some width
      | None when Signal.get_state gallery_width <> width ->
          (* Updating rows changes the measured element's height. Flush
             after the resize observer finishes delivering its batch. *)
          pending_width := Some width;
          ignore (Ui_effect.timeout ~scope:ctx.ui_scope 0 (fun () ->
            let latest = !pending_width in
            pending_width := None;
            Option.iter (Runtime.signal_set gallery_width) latest))
      | None -> ()
    end in
  let grid_body (columns, width) =
    if width = 0 then spacer ~height:card_height [] else
    let ws = windowed inst s in
    let config = ws, config in
    let grid ?rows key items =
      let rec chunks i acc remaining = match remaining with
        | [] -> List.rev acc
        | _ ->
            let cards = List.take columns remaining in
            let render () =
              row ~main:`start ~gap:Wr.gallery_column_gap ~min_width:0
                ~margin_bottom:row_gap
                (List.map (gallery_card ?rows inst ~width ~height:card_height ~config) cards) in
            chunks (i + 1) ((key ^ "-" ^ string_of_int i,
              float_of_int (card_height + row_gap), render) :: acc)
              (List.drop columns remaining) in
      chunks 0 [] items in
    let group i value rows =
      let key = "group-" ^ string_of_int i in
      (key, 40., fun () -> box ~margin_top:8 ~margin_bottom:8 [table_group_heading inst ws value])
      :: grid ~rows key (List.map (row_item_of ws) rows) in
    let rows = match ws.V.data with
      | Wr.VGrouped gs -> List.concat (List.mapi (fun i g -> group i g.Wr.gv g.Wr.grows) gs)
      | Wr.VGroupedList gs -> List.concat (List.mapi (fun i g ->
          group i g.Wr.glv (List.concat_map snd g.Wr.glparts)) gs)
      | _ -> grid "gallery" (flat_items ws) in
    if inst.V.virtualize then
      virtual_rows ~initial:2
        ~on_end:(fun () -> if more_view_rows inst s then (V.ops ()).V.o_load_more inst) rows
    else column ~min_width:0 (List.map (fun (_, _, render) -> render ()) rows)
  in
  column ~key:("gallery-" ^ inst.V.collapse_scope) ~gap:8 ~min_width:0 ~min_height:0 ~grow:1. ~on_frame:measure
    [ action_bar ~select_all:true inst
    ; reactive ~equal:(=) grid_body layout ])

let render_table inst s : t =
  let more = more_ref_rows inst s in
  let s = windowed inst s in
  match s.V.data with
  | Wr.VGrouped gs ->
      (* cljs places one virtualized list inside its border-t/pt-2 wrapper;
         its gap-2 is not between the group items. *)
      let last = List.length gs - 1 in
      column
        ~data_attrs:[ ("style", "border-top:1px solid hsl(var(--border));padding-top:8px") ]
        (List.mapi
           (fun i g ->
             let key = "g" ^ string_of_int i in
             foldable inst ~key
               ~title:
                 (box ~margin_top:8 ~margin_bottom:8
                    [ table_group_heading inst s g.Wr.gv ])
               ~body:
                 (grouped_table ~paginate:(more && i = last)
                    ~group_key:key inst ~rows:g.Wr.grows))
           gs)
  | Wr.VGroupedList gs ->
      let last_i = List.length gs - 1 in
      column
        ~data_attrs:[ ("style", "border-top:1px solid hsl(var(--border));padding-top:8px") ]
        (List.mapi
           (fun i g ->
             let last_j = List.length g.Wr.glparts - 1 in
             foldable inst ~key:("g" ^ string_of_int i)
               ~title:
                 (box ~margin_top:8 ~margin_bottom:8
                    [ table_group_heading inst s g.Wr.glv ])
               ~body:
                 (Logseq_el.fragment
                    (List.mapi
                       (fun j (buuid, rows) ->
                         let key = "g" ^ string_of_int i ^ "-" ^ string_of_int j in
                         foldable inst ~key
                           ~title:(text ~value:(row_title s buuid) [])
                           ~body:
                             (grouped_table
                                ~paginate:(more && i = last_i && j = last_j)
                                ~group_key:key inst ~rows))
                       g.Wr.glparts)))
           gs)
  | _ ->
      (* cljs view-table wraps the table in a random-uuid div *)
      box ~grow:1. ~accessibility_identifier:(Ui_services.env_random_uuid ())
        [ table_el ~paginate:more inst s ]

let error_el ~title ~content : t =
  column ~padding:4 ~margin_top:4 ~gap:4 ~border_width:1
    ~border_color:"hsl(var(--border))" ~style_class:"block-content-fallback-ui"
    [ text ~value:title ~foreground:"hsl(var(--destructive))" []
    ; text ~value:content [] ]

let result_body ?list_row_prefix inst (s : V.vstate) : t =
  let render () =
    match s.V.display_type with
    | "list" -> render_list ?list_row_prefix inst s
    | "gallery" -> render_gallery inst s
    | _ -> render_table inst s in
  let empty = Wr.row_count s.V.data = 0 in
  let status message extra =
    row ~key:"view-result-status" ~gap:8 ~cross:`center ~padding:8
      (text ~value:message ~data_attrs:["role", "status"] ~min_width:0 ~white_space:`nowrap ~overflow:`hidden
         ~text_overflow:`ellipsis ~foreground:"hsl(var(--muted-foreground))" [] :: extra) in
  match s.V.view_error with
  | Some error -> error_el ~title:(I.t "view/error") ~content:error
  | None when empty && s.V.loading ->
      if ref_view inst then Logseq_el.nothing else status (I.t "ui/loading") []
  | None when empty && String.trim s.V.input <> "" ->
      status (I.t1 "view/no-search-results" (String.trim s.V.input))
        [Ui_components.button ~variant:`outline ~size:`sm
          ~text:(I.t "view/clear-search")
          ~on_press:(fun _ ->
            V.clear_search inst ~close:false;
            Option.iter (fun el -> el.Ui_services.focus ())
              (Ui_services.dom_by_id (V.search_input_id inst))) []]
  | None when empty && s.V.filters <> [] ->
      status (I.t "view/no-matching-rows")
        [Ui_components.button ~variant:`outline ~size:`sm
          ~text:(I.t "view.filter/clear")
          ~on_press:(fun _ -> V.set_filters inst [] false) []]
  | None -> render ()

(* Ordinary content inside a projected row may paginate through the existing
   visibility sensor, but must not create another virtual list or window. *)
let pagination_tail inst (s : V.vstate) : t =
 Lui_elements.custom (fun ctx parent ->
  let key = Lui_ui.owner_name ctx
      ("view-page-" ^ string_of_int inst.V.id ^ "-" ^ string_of_int s.fetch_limit) in
  Lui_elements.mount ctx ?parent (Lazy_children.lazy_children ~key ~uuid:key ~min_height:1.
    ~render:(fun () -> Lui_elements.scoped (fun context ->
      ignore (Lui_ui.after context 0. (fun () -> (V.ops ()).V.o_load_more inst));
      (spacer ~height:1 [])))))

let result_el ?list_row_prefix inst (s : V.vstate) : t =
  if inst.V.virtualize then result_body ?list_row_prefix inst s
  else
    column ~key:"ordinary-view-content" ~min_width:0 ~gap:0
      [ result_body ?list_row_prefix inst s
      ; (if not s.loading && s.view_error = None && more_view_rows inst s
         then pagination_tail inst s else Logseq_el.nothing) ]
