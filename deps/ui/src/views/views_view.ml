(* View orchestrator — [view ~kind ~owner] is a Lui_elements.t the mount
   sites inline into their own trees (all-pages route, tag/property
   .page-tabs, right-sidebar object tabs, .custom-query-results shells).
   The element owns the inst lifecycle (create on mount, dispose on
   unmount), kicks the data-load chain, and implements view CRUD /
   object creation / export. The body repaints through a reactive on the
   vstate signal — nothing scans the DOM to find mounted views. *)

open Promise_ext
module D = Logseq_el
module V = Views_state
module Wr = Views_wire
module W = Wire
module I = I18n
module P = Views_popup
module A = Action
module M = Model
module Db = Views_db

open Lui_elements

type t = Lui_elements.t

let sig_of (inst : V.inst) : V.vstate Signal.signal =
  (Signal.value (inst.V.st))
let feature_of_kind = function
  | V.KAllPages -> "all-pages"
  | V.KTagPage _ -> "class-objects"
  | V.KPropertyPage _ -> "property-objects"
  | V.KQuery _ -> "query-result"
  | V.KLinkedRefs -> "linked-references"
  | V.KUnlinkedRefs -> "unlinked-references"

(* cljs create-view! default titles — the auto-triggered view names
   itself with the localized feature title *)
let default_view_title inst =
  match inst.V.feature with
  | "linked-references" -> I18n.t "view/linked-references"
  | "unlinked-references" -> I18n.t "view/unlinked-references"
  | _ -> (I.t "view/all")

let row_uuids_of (d : Wr.view_data) : string list =
  match d with
  | Wr.VFlat f -> f.rows
  | Wr.VGrouped gs -> List.concat_map (fun g -> g.Wr.grows) gs
  | Wr.VGroupedList gs ->
      List.concat_map (fun g -> List.concat_map snd g.Wr.glparts) gs
  | Wr.VEmpty -> []

let title_of_uuid inst u =
  let nonempty_prop_text v =
    let text = Wr.prop_text v in
    if text = "" then None else Some text
  in
  let fallback () =
    Option.value (Hashtbl.find_opt (V.get inst).V.ref_titles u) ~default:u
  in
  match Hashtbl.find_opt (V.get inst).V.blocks u with
  | Some b ->
      (match nonempty_prop_text (Option.value (W.get b "block/title") ~default:W.Nil) with
       | Some text -> text
       | None ->
           (match Option.bind (W.get b "logseq.property/value") nonempty_prop_text with
            | Some text -> text
            | None -> fallback ()))
  | None -> fallback ()

(* ---------- :view hiccup wire -> elements ---------- *)

(* :div.foo -> ("div", "foo"); namespaced :ui/x -> "x" *)
let hiccup_tag k =
  let base =
    match String.rindex_opt k '/' with
    | Some i -> String.sub k (i + 1) (String.length k - i - 1)
    | None -> k
  in
  match String.index_opt base '.' with
  | Some i ->
      ( String.sub base 0 i
      , String.sub base (i + 1) (String.length base - i - 1)
        |> String.map (fun c -> if c = '.' then ' ' else c) )
  | None -> (base, "")

let rec hiccup_attr_value = function
  | W.String s -> s
  | W.Keyword k -> k
  | W.Int n -> string_of_int n
  | W.Int64 n -> Int64.to_string n
  | W.Float f -> Printf.sprintf "%g" f
  | W.Bool b -> string_of_bool b
  | W.Array xs | W.List xs | W.Set xs ->
      String.concat " " (List.map hiccup_attr_value xs)
  | W.Map kvs ->
      String.concat " "
        (List.map
           (fun (k, v) ->
             let kn =
               match k with W.Keyword s -> s | _ -> Edn.to_string k
             in
             kn ^ ": " ^ hiccup_attr_value v ^ ";")
           kvs)
  | w -> Edn.to_string w

(* [:tag {attrs} children...] -> element; bare uuid -> hydrated title;
   other scalars -> edn text *)
let rec hiccup_els inst (w : W.t) : t list =
  match w with
  | W.Array (W.Keyword tag_k :: rest) | W.List (W.Keyword tag_k :: rest) ->
      let tag, shorthand_cls = hiccup_tag tag_k in
      let tag = String.lowercase_ascii tag in
      let attrs, children =
        match rest with
        | W.Map kvs :: tl ->
            ( List.filter_map
                (fun (k, v) ->
                  match k with
                  | W.Keyword name -> Some (name, hiccup_attr_value v)
                  | _ -> None)
                kvs
            , tl )
        | _ -> ([], rest)
      in
      let attrs =
        if shorthand_cls = "" then attrs
        else
          ("class", shorthand_cls)
          :: List.filter (fun (k, _) -> k <> "class") attrs
      in
      let children = List.concat_map (hiccup_els inst) children in
      if Render_html_safety.allowed_tag tag then
        (* TODO(component): :view hiccup takes arbitrary user tags +
           attrs — no fixed component kind; keep dom for element nodes *)
        let children = if Render_html_safety.drops_contents tag then [] else children in
        [ Logseq_el.el ~tag
            ~attrs:(Render_html_safety.sanitize_attrs ~tag attrs) children ]
      else if Render_html_safety.drops_contents tag then []
      else children
  | W.Array xs | W.List xs | W.Set xs ->
      List.concat_map (hiccup_els inst) xs
  | W.String s -> [ text ~value:s [] ]
  | W.Uuid u ->
      (* the row title may itself contain [[uuid]]/#[[uuid]] refs —
         inline-parse so nested refs resolve (cljs map-inline) *)
      Render_inline.parse ~self:u (title_of_uuid inst u)
  | w -> [ text ~value:(Edn.to_string w) [] ]

let rec hiccup_title_text inst = function
  | (W.Array (W.Keyword _ :: children) | W.List (W.Keyword _ :: children)) ->
      let children = match children with W.Map _ :: rest -> rest | _ -> children in
      String.concat "" (List.map (hiccup_title_text inst) children)
  | W.Array children | W.List children | W.Set children ->
      String.concat "" (List.map (hiccup_title_text inst) children)
  | W.String s -> s
  | W.Uuid u -> title_of_uuid inst u
  | w -> Edn.to_string w

(* ---------- elements ---------- *)

(* remount key for the body segment: row-relevant fields only — selection,
   collapsed groups, search input and popup state stay reactive inside a
   mounted body instead of rebuilding it *)
let body_equal ~live_rows (a : V.vstate) (b : V.vstate) =
  (live_rows || (a.V.data = b.V.data && a.V.blocks == b.V.blocks
                         && a.V.list_models == b.V.list_models))
  && a.V.view_error = b.V.view_error
  && a.V.display_type = b.V.display_type
  && a.V.columns = b.V.columns
  && a.V.hidden = b.V.hidden
  && a.V.hidden_explicit = b.V.hidden_explicit
  && a.V.ordered = b.V.ordered
  && a.V.pinned = b.V.pinned
  && a.V.group_by = b.V.group_by
  && a.V.group_sort_by = b.V.group_sort_by
  && a.V.group_desc = b.V.group_desc
  && a.V.sorting = b.V.sorting
  && (Wr.has_rows a.V.data ||
      (a.V.loading = b.V.loading && a.V.input = b.V.input
       && (a.V.filters = []) = (b.V.filters = [])))
  && a.V.query_rows = b.V.query_rows
  && a.V.query_scalar_rows = b.V.query_scalar_rows
  && a.V.query_view = b.V.query_view
  && a.V.query_error = b.V.query_error
  && a.V.is_advanced = b.V.is_advanced
  && a.V.query_has_settings = b.V.query_has_settings
  && a.V.qsrc = b.V.qsrc
  && a.V.view_uuid = b.V.view_uuid
  (* Saving a column width refreshes the view catalog. Table widths are
     bound to the live state, so keep the measured header and any new
     pointer capture while that write comes back. *)
  && (a.V.display_type = "table" || a.V.views = b.V.views)
  && a.V.asset_class = b.V.asset_class
  && a.V.pdf_annotations = b.V.pdf_annotations
  && a.V.pdf_annotation_children = b.V.pdf_annotation_children
  && a.V.pdf_expanded = b.V.pdf_expanded

let body_eq = body_equal ~live_rows:false

(* Result refreshes must not retire the active filter editor's draft or focus. *)
let body_el ?(equal=body_eq) inst : t =
  column ~gap:0 ~min_width:0 ~min_height:0 ~margin_top:4 ~style_class:"ls-view-body" ~grow:1.
    [ Views_head.filters_row ~margin_bottom:8 inst
    ; reactive ~equal (Views_table.result_el inst) (sig_of inst)
    ]

let reference_section_visible (s : V.vstate) =
  Wr.has_rows s.V.data || s.V.view_error <> None
  || (s.V.data <> Wr.VEmpty
      && (s.V.filters <> [] || s.V.input <> ""
          || s.V.ref_includes <> [] || s.V.ref_excludes <> []))

(* cljs views.cljs view: view container > div > .flex.flex-col.gap-2 >
   .flex.flex-col.gap-2.grid > foldable(key="view") with the whole body
   inside ls-foldable-content *)
let view_el inst : t =
  (* ref rows mount a prefix of the decoded result. [fetch_limit] is
     that prefix; without it in the equality the body keeps the empty
     first frame after the batch lands. Other features ignore it. *)
  let equal a b =
    let live_rows =
      Views_table.retains_flat_table inst a && Views_table.retains_flat_table inst b
    in
    body_equal ~live_rows a b
    &&
    match inst.V.kind with
    | V.KLinkedRefs | V.KUnlinkedRefs ->
        a.V.fetch_limit = b.V.fetch_limit
        && (not inst.V.virtualize || V.Sset.equal a.V.collapsed_groups b.V.collapsed_groups)
    | _ when inst.V.virtualize && a.V.display_type = "list" ->
        V.Sset.equal a.V.collapsed_groups b.V.collapsed_groups
    | _ -> true
  in
  let inner =
    column ~gap:0 ~grow:1. ~min_width:0 ~min_height:0
      [ Views_table.foldable inst ~key:"view"
          ~title:(Views_head.render_head inst)
          ~body:(body_el ~equal inst) ]
  in
  if not (Views_table.ref_view inst) then inner
  else
    if_ ~test:(reactive reference_section_visible (Signal.value inst.V.st)) inner

let full_text_query = function
  | Views_query.QDsl dsl -> String.starts_with ~prefix:"\"" dsl
  | _ -> false

(* The result subtree is independent of the settings panel. *)
let query_content_key (s : V.vstate) =
  match Views_query.parse_src_result s.V.qsrc with
  | Error message -> `Error message
  | Ok Views_query.QBlank -> `Blank
  | Ok source ->
      let plain_text = full_text_query source in
      match s.V.query_error, s.V.query_view with
      | Some message, _ -> `Error message
      | None, Some (Ok view) -> `Custom view
      | None, Some (Error message) -> `Custom_error message
      | None, None ->
          if s.V.query_scalar_rows <> [] then
            `Scalar (List.filter (function W.Nil -> false | _ -> true) s.V.query_scalar_rows)
          else if plain_text || s.V.query_rows <> [] || (s.V.loading && s.V.data <> Wr.VEmpty) then `Table
          else if s.V.loading then `Loading
          else `Empty

let query_content inst (s : V.vstate) : t =
  match query_content_key s with
  | `Blank -> spacer ~key:"blank" []
  | `Custom W.Nil -> D.nothing
  | `Custom view ->
    (* :view fn output replaces the default table (cljs custom-query) *)
    column ~min_width:0 ~gap:0 (hiccup_els inst view)
  | `Custom_error message ->
    text ~value:(I.tf "query/custom-view-error" [message]) []
  | `Error error ->
    Views_table.error_el ~title:(I.t "query/error") ~content:error
  | `Scalar [] -> D.nothing
  | `Scalar rows ->
    list
      (List.map
         (fun item ->
           let v =
             match item with
             | W.String s -> s
             | other -> Edn.to_string other
           in
           list_item ~text:v [])
         rows)
  | `Table ->
    (* Raw block results can produce an empty filtered view. *)
    column ~style_class:"query-result" ~gap:0 ~grow:1. ~min_width:0 ~min_height:0
      [ Views_table.foldable inst ~key:"qr"
          ~title:(Views_head.render_head inst)
          ~body:(body_el inst) ]
  | `Empty ->
    Ui_components.with_props [Ui_components.Prop.opacity 0.9]
      (text ~font_size:"0.875rem" ~margin_top:8 ~value:(I.t "search/no-result") [])
  | `Loading -> spacer ~key:"query-loading" []

let fetch_props ?idents (state : V.vstate) ~reload ~fresh ~on_error f =
  if state.V.props_loaded && not reload then f state.V.all_props
  else
    Db.get_all_properties ?idents ~on_error (fun props ->
      if fresh () then begin
        let all_props = Hashtbl.create 17 in
        List.iter
          (fun p ->
            match
              Wr.ident_of_value
                (Option.value (W.get p "db/ident") ~default:W.Nil)
            with
            | Some id -> Hashtbl.replace all_props id p
            | None -> ())
          props;
        f all_props
      end)

let ensure_builder_properties inst =
  let state = V.get inst in
  if not state.V.props_loaded && not state.V.is_advanced then
    fetch_props state ~reload:false ~fresh:(V.current_context ())
      ~on_error:(fun () -> Toast.error (I.t "query/error"))
      (fun all_props -> V.update inst (fun s -> { s with V.all_props; props_loaded = true }))

let toggle_query_settings inst =
  let opening = not (V.get inst).V.query_editor_open in
  V.update inst (fun s -> { s with V.query_editor_open = opening });
  if opening then begin
    (* A folded query has no result view to load its value block. *)
    if not (V.get inst).V.query_has_settings && not (Views_query.has_results_owner inst) then
      Views_query.refresh_block inst (fun () -> ());
    ensure_builder_properties inst
  end

let query_setting_el inst (s : V.vstate) : t =
  let label = if s.V.query_editor_open then I.t "block/hide-query" else I.t "block/set-query" in
  Ui_components.icon_button ~key:"qs" ~variant:`ghost ~size:`icon
    ~width:24 ~height:24 ~style_class:"ls-query-setting"
    ~transition:"opacity .3s ease-in"
    ~foreground:"var(--ls-secondary-text-color, var(--lx-gray-11))"
    ~label ~tooltip:label ~data_attrs:[ "data-tooltip", "" ]
    ~icon:(`app "settings")
    ~on_press:(fun _ -> toggle_query_settings inst)
    []

let query_builder_el inst ~active (s : V.vstate) : t =
  let tree = Views_builder.tree_for inst in
  let current () = active () && Views_builder.tree_for inst == tree in
  let untitled =
    Ui_components.with_props
      [ Ui_components.Prop.opacity 0.75; Ui_components.Prop.hover_opacity 1. ]
      (text ~font_size:"1rem" ~value:(I.t "block/untitled-query") [])
  in
  match Views_query.parse_src_result s.V.qsrc with
  | Ok (Views_query.QDatalog query) -> (
      match W.map_get_string query "title" with
      | Some title -> text ~font_weight:500 ~value:title []
      | None -> untitled)
  | _ when s.V.is_advanced -> untitled
  | Ok _ when s.V.query_editor_open -> untitled
  | Error _ -> D.nothing
  | Ok _ ->
      let missing ident = not (Hashtbl.mem s.V.all_props ident) in
      if not s.V.loading && List.exists missing (Views_builder.property_idents !tree) then
        ensure_builder_properties inst;
      row ~key:"query-builder-header" ~style_class:"block-head-wrap"
        ~cross:`center ~gap:4 ~min_width:0 ~flex_wrap:`wrap
        [ Views_builder.builder_el inst ~tree ~active:current ]

let query_view_el inst : t =
  column ~gap:0 ~min_width:0 ~min_height:0 ~grow:1.
    [ column ~gap:0 ~min_width:0 ~min_height:0 ~grow:1.
        [ reactive ~equal:(fun a b -> query_content_key a=query_content_key b
            && (match a.V.query_view with
                | None | Some (Ok W.Nil | Error _) -> true
                | Some (Ok _) -> a.V.blocks == b.V.blocks && a.V.list_models == b.V.list_models))
            (query_content inst) (sig_of inst)
        ]
    ]

(* ---------- data load ---------- *)

let pdf_annotation_query =
  "[:find [(pull ?a [:db/id :block/uuid :block/title :block/order \
     :logseq.property.pdf/hl-page :logseq.property.pdf/hl-value \
     :logseq.property.pdf/hl-type \
     {:logseq.property.pdf/hl-color [:db/id :db/ident :block/title]} \
     {:logseq.property/asset [:db/id :block/uuid :logseq.property.asset/external-url]} \
     {:logseq.property.pdf/hl-image [:db/id :block/uuid]}]) ...] \
    :where [?a :logseq.property/asset ?pdf] \
    [?a :logseq.property.pdf/hl-image ?image] \
    (not [?a :logseq.property/deleted-at])]"

let wire_number = function
  | W.Int n -> Some (float_of_int n)
  | W.Int64 n -> Some (Int64.to_float n)
  | W.Float n -> Some n
  | W.String s -> float_of_string_opt s
  | _ -> None

let annotation_position_value annotation key =
  match W.get annotation "logseq.property.pdf/hl-value" with
  | Some value -> (
      match Option.bind (W.get value "position") (fun position -> W.get position "bounding") with
      | Some bounding -> (
          match Option.bind (W.get bounding key) wire_number with
          | Some n -> n
          | None -> Float.max_float)
      | None -> Float.max_float)
  | None -> Float.max_float

let annotation_number attr annotation =
  match Option.bind (W.get annotation attr) wire_number with
  | Some n -> n
  | None -> Float.max_float

let compare_floats left right =
  if left < right then -1 else if left > right then 1 else 0

let compare_pdf_annotations left right =
  let next result next = if result <> 0 then result else next () in
  next
    (compare_floats
       (annotation_number "logseq.property.pdf/hl-page" left)
       (annotation_number "logseq.property.pdf/hl-page" right))
    (fun () ->
      next
        (compare_floats (annotation_position_value left "y1")
           (annotation_position_value right "y1"))
        (fun () ->
          next
            (compare_floats (annotation_position_value left "x1")
               (annotation_position_value right "x1"))
            (fun () ->
              next
                (compare_floats (annotation_number "block/order" left)
                   (annotation_number "block/order" right))
                (fun () ->
                  compare_floats (annotation_number "db/id" left)
                    (annotation_number "db/id" right)))))

let pdf_annotation_index rows =
  let annotations = List.sort compare_pdf_annotations rows in
  List.fold_left
    (fun (image_map, child_map) annotation ->
       match
         ( Option.bind (W.get annotation "logseq.property.pdf/hl-image") (fun image ->
               W.map_get_uuid image "block/uuid")
         , Option.bind (W.get annotation "logseq.property/asset") (fun pdf ->
               W.map_get_uuid pdf "block/uuid") )
       with
       | Some image_uuid, Some pdf_uuid ->
           let children =
             Option.value ~default:[] (V.Smap.find_opt pdf_uuid child_map)
             @ [ image_uuid ]
           in
           ( V.Smap.add image_uuid annotation image_map
           , V.Smap.add pdf_uuid children child_map )
       | _ -> (image_map, child_map))
    (V.Smap.empty, V.Smap.empty)
    annotations


let load_pdf_annotation_index inst ~fresh =
  ignore
    ((let* rows =
       Runtime.invoke2 "thread-api/q" (W.String (Db.repo ()))
         (W.Array [W.String pdf_annotation_query])
     in
     (if fresh () then
       let pdf_annotations, pdf_annotation_children = pdf_annotation_index (W.elems rows) in
       V.update inst (fun s ->
         { s with V.pdf_annotations; pdf_annotation_children }));
     Js.Promise.resolve ())
    |> Js.Promise.catch (fun error ->
       Ui_services.log_error ("Could not load PDF annotations", error);
       Js.Promise.resolve ()))

let ref_kind inst =
  match inst.V.kind with
  | V.KLinkedRefs | V.KUnlinkedRefs -> true
  | _ -> false

(* One in-flight reference batch per view. A second virt-end in the
   same frame (or a stale get-blocks finishing after a refresh) must
   not start another 48-uuid fetch or clear the newer ticket. *)
let ref_inflight : (int, int) Hashtbl.t = Hashtbl.create 4
let ref_ticket = ref 0

let ref_busy inst = Hashtbl.mem ref_inflight inst.V.id

let ref_begin inst =
  incr ref_ticket;
  let t = !ref_ticket in
  Hashtbl.replace ref_inflight inst.V.id t;
  t

let ref_end inst t =
  match Hashtbl.find_opt ref_inflight inst.V.id with
  | Some t' when t' = t -> Hashtbl.remove ref_inflight inst.V.id
  | _ -> ()

(* block-ref-count walks every referring entity. Run it only after
   this view's get-blocks has returned, and only for the route page,
   so it cannot sit ahead of the first reference rows. A remount is
   a new inst id and kicks again. *)
let extras_once : (int, unit) Hashtbl.t = Hashtbl.create 4

let kick_page_extras inst =
  if inst.V.kind = V.KLinkedRefs && not (Hashtbl.mem extras_once inst.V.id)
  then
    match (Runtime.model ()).M.route_page with
    | Some p -> (
        match p.M.page_uuid, inst.V.owner with
        | Some u, W.Uuid u' when u = u' ->
            Hashtbl.add extras_once inst.V.id ();
            !Runtime.refresh_page_side p
        | _ -> ())
    | None -> ()

let dedupe_uuids xs =
  let seen = Hashtbl.create (max 1 (List.length xs)) in
  List.filter
    (fun u ->
      if Hashtbl.mem seen u then false
      else (
        Hashtbl.add seen u ();
        true))
    xs

let copy_blocks src =
  let dst = Hashtbl.create (max 16 (Hashtbl.length src)) in
  Hashtbl.iter (Hashtbl.add dst) src;
  dst

let share_blocks old blocks =
  if Hashtbl.length old = Hashtbl.length blocks
     && Hashtbl.fold
          (fun uuid block same -> same && Hashtbl.find_opt old uuid = Some block)
          blocks true
  then old
  else blocks

let on_journals = function
  | Model.Home | Model.Journals -> true
  | _ -> false

let share_journal_blocks old blocks =
  let shared = share_blocks old blocks in
  if shared == old then old
  else begin
    let result = Hashtbl.copy blocks in
    Hashtbl.filter_map_inplace (fun uuid block ->
      match Hashtbl.find_opt old uuid with
      | Some prior when prior = block -> Some prior
      | _ -> Some block) result;
    result
  end

(* Published maps are read-only; updates copy them before merging. Compare
   against one result so identical journal queries share their snapshots. *)
let share_journal_result =
  let previous = ref None in
  fun (state : V.vstate) ->
    let repo = Runtime.repo () in
    let blocks, all_props, query_rows, data =
      match !previous with
      | Some (source, blocks, props, rows, data) when source = repo ->
          share_journal_blocks blocks state.blocks, share_blocks props state.all_props,
          (if rows = state.query_rows then rows else state.query_rows),
          (if data = state.data then data else state.data)
      | _ -> state.blocks, state.all_props, state.query_rows, state.data in
    previous := Some (repo, blocks, all_props, query_rows, data);
    {state with blocks; all_props; query_rows; data}

let fail_view inst gen () =
  if V.fetch_fresh inst gen then
    V.update inst (fun s -> { s with V.loading = false; view_error = Some "" })

let collapsed_updates_for_list_rows rows =
  let add = ref Editor_state.String_set.empty in
  let rem = ref Editor_state.String_set.empty in
  let rec walk = function
    | W.Map _ as block ->
        let uuid =
          Option.get (W.map_get_uuid block "block/uuid")
        in
        (match W.get block "block/collapsed?" with
        | Some (W.Bool true) -> add := Editor_state.String_set.add uuid !add
        | Some (W.Bool false) | None ->
            rem := Editor_state.String_set.add uuid !rem
        | Some _ -> invalid_arg "List block collapsed flag must be a boolean");
        (match W.get block "block/children" with
        | None -> ()
        | Some (W.Array children | W.List children | W.Set children) ->
            List.iter walk children
        | Some _ -> invalid_arg "List block children must be a collection")
    | W.Array blocks | W.List blocks | W.Set blocks -> List.iter walk blocks
    | _ -> invalid_arg "List block tree node must be a map"
  in
  List.iter (fun (_, block) -> walk block) rows;
  !add, !rem

let rec wire_references acc = function
  | W.Uuid uuid -> uuid::acc
  | W.Array values | W.List values | W.Set values ->
      List.fold_left wire_references acc values
  | W.Map kvs ->
      List.fold_left (fun acc (_, value) -> wire_references acc value) acc kvs
  | _ -> acc

let rec watch_model_tree inst (b : Model.block) =
  Option.iter (V.watch_entity inst) b.Model.block_uuid;
  List.iter (watch_model_tree inst) b.Model.block_children;
  List.iter (watch_model_tree inst) b.Model.block_embed_children

let watch_loaded_blocks inst blocks list_models =
  Hashtbl.iter
    (fun uuid block ->
      V.watch_entity inst uuid;
      List.iter (V.watch_entity inst) (wire_references [] block))
    blocks;
  Hashtbl.iter (fun _ row -> watch_model_tree inst row) list_models

let rec embed_tree_uuids acc (b : Model.block) =
  let acc =
    match b.Model.block_uuid with
    | Some uuid -> Editor_state.String_set.add uuid acc
    | None -> acc
  in
  let acc = List.fold_left embed_tree_uuids acc b.Model.block_children in
  List.fold_left embed_tree_uuids acc b.Model.block_embed_children

let embedded_collapse_updates rows add =
  let rec collect acc (b : Model.block) =
    let acc = List.fold_left embed_tree_uuids acc b.block_embed_children in
    List.fold_left collect acc b.block_children
  in
  let all = List.fold_left collect Editor_state.String_set.empty rows in
  add, Editor_state.String_set.diff all add

(* List rows remain wire values for filtering and columns, but embed
   hydration is inherently tree-shaped. Decode only the visible row roots,
   reuse the page-outline embed filler unchanged, and keep the resulting
   models beside the wire table for the static list renderer. *)
let hydrate_list_row_models ~current repo row_set blocks =
  if Hashtbl.length row_set = 0 then
    Js.Promise.resolve ([], None)
  else
    let pairs =
      List.filter_map
        (fun block ->
          match W.map_get_uuid block "block/uuid" with
          | Some uuid when Hashtbl.mem row_set uuid -> Some (uuid, block)
          | Some _ | None -> None)
        blocks
    in
    let models = List.map (fun (_, block) -> Decode.block_of_wire block) pairs in
    let collapsed = ref Editor_state.String_set.empty in
    let* rows =
      Outliner_ops.fill_embed_children ~current repo [] collapsed models
    in
    let row_add, row_rem = collapsed_updates_for_list_rows pairs in
    let embed_add, embed_rem = embedded_collapse_updates rows !collapsed in
    let updates = Editor_state.String_set.union row_add embed_add,
      Editor_state.String_set.union row_rem embed_rem in
    Js.Promise.resolve (List.combine (List.map fst pairs) rows, Some updates)

(* Hydrate the requested window without publishing any intermediate state. *)
let fetch_blocks ?(merge = false) ?(metadata = true) ?(fresh = fun () -> true)
    ?(on_error = fun () -> ())
    ?(finally = fun () -> ()) ?(breadcrumb_uuids = []) (state : V.vstate) ~list_row_uuids uuids f =
  let references = wire_references in
  let filter_refs=List.fold_left (fun acc (clause:V.filter_clause) ->
    match clause.c_val with Some value -> references acc value | None -> acc) [] state.V.filters in
  let uuids=dedupe_uuids (uuids @ List.rev filter_refs) in
  let list_row_uuids = if state.V.display_type = "list" then list_row_uuids else [] in
  let child_uuids = Hashtbl.create (max 1 (List.length list_row_uuids)) in
  List.iter
    (fun uuid -> Hashtbl.replace child_uuids uuid ())
    list_row_uuids;
  let apply ?collapse_updates blocks list_models =
    Fun.protect ~finally (fun () ->
        if fresh () then
          let apply_collapsed ~current =
            Option.iter
              (fun (add, rem) ->
                Outliner_ops.merge_collapsed ~current add rem)
              collapse_updates
          in
          f (share_blocks state.V.blocks blocks)
            (share_blocks state.V.list_models list_models) apply_collapsed)
  in
  if not (fresh ()) then finally ()
  else if uuids = [] then
    apply
      (if merge then state.V.blocks else Hashtbl.create 0)
      (if merge then copy_blocks state.V.list_models else Hashtbl.create 0)
  else
    let blocks =
      if merge then copy_blocks state.V.blocks
      else Hashtbl.create (max 16 (List.length uuids))
    in
    let list_models =
      if merge then copy_blocks state.V.list_models
      else Hashtbl.create (max 4 (List.length list_row_uuids))
    in
    let breadcrumbs = V.Sset.of_list breadcrumb_uuids in
    let fail () = finally (); on_error () in
    Db.get_blocks uuids ~metadata ~breadcrumb_for:(fun uuid -> V.Sset.mem uuid breadcrumbs)
      ~children_for:(fun uuid ->
        if Hashtbl.mem child_uuids uuid then Db.Complete_tree
        else Db.No_children)
      ~on_error:fail (fun bs ->
        if not (fresh ()) then finally () else
        ignore ((let* row_pairs, collapse_updates =
          hydrate_list_row_models ~current:fresh (Db.repo ()) child_uuids bs
        in
        if not (fresh ()) then Js.Promise.resolve (finally ()) else begin
        List.iter (fun b ->
          match W.map_get_uuid b "block/uuid" with
          | Some uuid -> Hashtbl.replace blocks uuid b
          | None -> ()) bs;
        let rows = List.map snd row_pairs in
        List.iter (fun (uuid, row) -> Hashtbl.replace list_models uuid row) row_pairs;
        let titles =
          let rec collect_block acc (b : Model.block) =
            List.fold_left collect_block (b.Model.block_title :: acc) b.Model.block_children
          in
          let acc = List.fold_left collect_block [] rows in
          List.fold_left (fun acc b ->
            match W.map_get_string b "block/title" with
            | Some t -> t :: acc
            | None -> acc) acc bs
        in
        let refs = Outliner_ops.prefetch_title_refs ~current:fresh (Db.repo ()) titles in
        let areas = Properties_state.prime_block_tree_areas ~current:fresh rows in
        let* () = refs in
        let* () = areas in
        apply ?collapse_updates blocks list_models;
        Js.Promise.resolve () end)
        |> Db.catch_quiet ~on_error:fail))

let load_blocks ?(merge = false) ?(metadata = true) ?(fresh = fun () -> true)
    ?on_error ?(finally = fun () -> ()) ?fetch_limit ?(list_row_uuids = []) ?breadcrumb_uuids inst uuids f =
  fetch_blocks ~merge ~metadata ~fresh ?on_error ~finally ?breadcrumb_uuids (V.get inst) ~list_row_uuids uuids
    (fun blocks list_models collapse ->
      collapse ~current:fresh;
      V.update inst (fun s ->
        { s with V.blocks; list_models; fetch_limit = Option.value fetch_limit ~default:s.V.fetch_limit });
      watch_loaded_blocks inst blocks list_models;
      f ())

let fetch_column_properties ?asset_class:known_asset_class inst ~fresh ~on_error all_props f =
  let apply asset_class props =
    if fresh () then begin
      List.iter
        (fun prop ->
          match W.map_get_uuid prop "block/uuid" with
          | Some uuid -> V.watch_entity inst uuid
          | None -> ())
        props;
      f ~asset_class props
    end
  in
  match inst.V.kind with
  | V.KTagPage owner_uuid ->
      (* cljs objects.cljs build-class-object-columns: the Asset class
         gets an extra "File" column — detect it by the class ident *)
      let asset_class = ref known_asset_class and class_props = ref None in
      let finish () =
        match !asset_class, !class_props with
        | Some is_asset, Some props -> apply is_asset props
        | _ -> ()
      in
      (if !asset_class = None then
         Db.pull_many "[:db/ident]" [ owner_uuid ] ~on_error (fun ents ->
           if fresh () then begin
             asset_class := Some (
               match ents with
               | [ e ] ->
                   W.as_keyword
                     (Option.value (W.get e "db/ident") ~default:W.Nil)
                   = Some "logseq.class/Asset"
               | _ -> false);
             finish ()
           end));
      (* thread-api entity refs take lookup-refs, not bare uuids *)
      Db.get_class_properties
        ~on_error
        (W.List [ W.Keyword "block/uuid"; W.Uuid owner_uuid ])
        (fun props ->
          if fresh () then begin
            class_props := Some props;
            finish ()
          end)
  | V.KPropertyPage owner_uuid ->
      (* cljs build-property-object-columns: the property itself is the
         only property column *)
      let props = Hashtbl.fold (fun _ prop acc ->
        if W.map_get_uuid prop "block/uuid" = Some owner_uuid then prop :: acc
        else acc) all_props [] in
      apply false props
  | _ -> apply false []

let hydrate_rows ~current ~metadata ~batch inst rows =
  let data = (V.get inst).V.data in
  let fresh () =
    current () && Runtime.repo () = inst.V.mounted_repo && (V.get inst).V.data == data
  in
  let rec load ~retry size = function
    | [] -> ()
    | rows ->
        let on_error () =
          if fresh () then
            if retry then load ~retry:false size rows
            else Ui_services.log_error_message "[views] Failed to load remaining table rows"
        in
        load_blocks ~merge:true ~metadata ~fresh ~on_error
          inst (List.take size rows)
          (fun () -> load ~retry:true (2 * size) (List.drop size rows))
  in
  load ~retry:true batch rows

(* Fetch using the next configuration, then install it with the result. *)
let rec load_view_data ?visible_rows ?(fetch_limit = 0) ?(row_offset = 0) ?(built_in=false)
    ?on_ready ?(resume = fun f -> f ()) ?(selecting=false) ?(reset_table_window=false)
    ?(configure = Fun.id) ?(after = fun () -> ()) inst =
  let gen = V.new_fetch inst in
  V.clear_resource_watch inst;
  inst.V.pending_data := Some gen;
  if selecting then inst.V.pending_selection := Some gen;
  let previous = V.get inst in
  let state = configure previous in
  let context = V.ctx_of ~state inst in
  let table_offset =
    match previous.V.table_offset with
    | Some offset when not reset_table_window && previous.V.view_uuid = state.V.view_uuid
                       && V.ctx_of ~state:previous inst = context -> offset
    | _ -> 0
  in
  let ctx =
    let table = W.get context "all-pages-table?" <> None in
    match context with
    | W.Map kvs when table_offset > 0 && table ->
        W.Map ((W.kw "row-offset", W.Int table_offset) :: kvs)
    | W.Map kvs when fetch_limit > 0 && not table ->
        W.Map
          ((W.kw "initial-row-count", W.Int fetch_limit)
          :: List.filter (fun (k, _) -> k <> W.kw "initial-row-count") kvs)
    | ctx -> ctx
  in
  let view_uuid = state.V.view_uuid in
  let key = Db.key_view_data view_uuid ctx in
  let watch_keys = ref [] in
  let watch_seen = Hashtbl.create 64 in
  let watch_all = ref false in
  let remember_watch snap keys =
    List.iter
      (fun resource_key ->
        let keys, all = Wr.snapshot_slot_watch snap resource_key in
        watch_all := !watch_all || all;
        List.iter
          (fun key ->
            if not (Hashtbl.mem watch_seen key) then begin
              Hashtbl.add watch_seen key ();
              watch_keys := key :: !watch_keys
            end)
          keys)
      keys
  in
  let remaining_rows = ref [] in
  let hydrate_batch = ref visible_rows in
  let hydrate_metadata = ref true in
  (* Start before the first paint so the rest of the table is ready when it
     scrolls into view. The rows nearest the viewport arrive first; batches
     double, so long tables still take few requests. *)
  let pending_hydration () =
    match !hydrate_batch, !remaining_rows with
    | Some batch, (_ :: _ as rows) -> Some (!hydrate_metadata, batch, rows)
    | _ -> None
  in
  let hydrate_remaining () =
    Option.iter
      (fun (metadata, batch, rows) -> hydrate_rows ~current:(fun () -> V.fetch_fresh inst gen) ~metadata ~batch inst rows)
      (pending_hydration ()) in
  let commit_watch () = V.set_resource_watch inst !watch_keys !watch_all in
  let fresh () = V.fetch_fresh inst gen in
  let publish update collapse =
    if fresh () && !(inst.V.pending_data) = Some gen then begin
      inst.V.pending_data := None;
      inst.V.pending_selection := None;
      let update s =
        let result = update (configure s) in
        match inst.V.kind with
        | V.KQuery _ when on_journals (Runtime.route ()) -> share_journal_result result
        | _ -> result in
      match on_ready with
      | Some ready -> ready (update (V.get inst), collapse, pending_hydration ())
      | None ->
          collapse ~current:fresh;
          V.update inst update;
          kick_page_extras inst;
          after ();
          hydrate_remaining ()
    end
  in
  let finish update collapse =
    if fresh () then resume (fun () -> publish update collapse) in
  let no_collapse ~current:_ = () in
  let on_error () =
    if row_offset > 0 then begin
      if fresh () then inst.V.pending_data := None
    end else
      finish (fun s -> { s with V.loading = false; view_error = Some "" }) no_collapse
  in
  let apply ?(windows = []) ?known_asset_class = function
    | _ when not (fresh ()) -> ()
    | None -> on_error ()
    | Some v when row_offset > 0 && W.get v "error" <> None -> on_error ()
    | Some v when W.get v "error" <> None ->
        let error = Option.get (W.get v "error") in
        let message = Option.get (Views_query.error_message error) in
        finish (fun s ->
            { s with V.data = Wr.VEmpty; view_error = Some message; loading = false })
          no_collapse
    | Some v ->
        let window = Wr.join_flat_windows (Wr.decode_view_data v) windows in
        let data =
          if row_offset = 0 then Some window
          else
            match state.V.data, window with
            | Wr.VFlat old, Wr.VFlat next when old.count = next.count && next.rows <> [] ->
                let loaded = Hashtbl.create row_offset in
                List.iter (fun uuid -> Hashtbl.replace loaded uuid ()) old.rows;
                if List.exists (Hashtbl.mem loaded) next.rows then None
                else Some (Wr.join_flat_windows state.V.data [window])
            | _ -> None
        in
        match data with
        | None ->
            (* Insertion or deletion may have moved the offset boundary.
               Rebuild the loaded prefix against the latest snapshot. *)
            load_view_data inst
        | Some (Wr.VFlat { rows = []; count; _ })
          when table_offset > 0 && count > 0 ->
            load_view_data ~reset_table_window:true ~after ?on_ready inst
        | Some data ->
        let decoded = Wr.row_count data in
        let result_count = Wr.row_count_distinct data in
        let wire_count = Option.value (W.map_get_int v "count") ~default:0 in
        let items_count =
          match data with
          | Wr.VGrouped _ | Wr.VGroupedList _ when ref_kind inst ->
              max result_count wire_count
          | Wr.VGrouped _ | Wr.VGroupedList _ -> result_count
          | Wr.VFlat _ | Wr.VEmpty -> max result_count wire_count
        in
        let query_idents =
          match Wr.query_property_idents v with
          | Some idents -> idents
          | None -> state.V.query_idents
        in
        let ref_pages_count = Wr.decode_ref_counts v in
        let limit =
          let limit = max state.V.fetch_limit fetch_limit in
          if ref_kind inst then min decoded (max Wr.ref_window limit)
          else limit
        in
        let blocks_ready = ref None and columns_ready = ref None in
        let table_rows = W.get v "table-rows" in
        (* A query needs only its columns, its builder filters, and the saved
           filters, sorting and grouping, which may name hidden columns. The
           builder loads the full property catalog when it opens. *)
        let property_idents =
          match inst.V.kind with
          | V.KQuery _ when not state.V.query_editor_open ->
              let filters =
                if state.V.is_advanced then []
                else Views_builder.property_idents (Views_builder.tree_of_src state.V.qsrc)
              in
              let saved =
                List.map (fun (clause : V.filter_clause) -> clause.c_prop) state.V.filters
                @ List.map (fun item -> item.V.s_id) state.V.sorting
                @ Option.to_list (V.effective_group_by state)
              in
              Some (List.sort_uniq String.compare (query_idents @ filters @ saved))
          | _ -> None
        in
        let commit () =
          match !blocks_ready, !columns_ready with
          | Some (blocks, list_models, collapse), Some (all_props, asset_class, columns)
              ->
              let references keep = List.concat_map (fun (clause : V.filter_clause) ->
                if keep clause then Option.fold ~none:[] ~some:(wire_references []) clause.c_val
                else []) state.V.filters in
              let targets = match table_rows with
                | Some (W.Array _) ->
                    (* The row window carries only its own rows, so the
                       filter values are not in [blocks]. *)
                    List.map (fun uuid -> uuid, uuid) (references (fun _ -> true))
                | _ ->
                    references (fun clause ->
                      List.exists (fun c -> c.V.c_id = clause.c_prop && V.node_property c) columns)
                    |> List.filter_map (fun uuid ->
                      Option.bind (Hashtbl.find_opt blocks uuid) (fun block ->
                        Option.map (fun title -> uuid, title) (W.map_get_string block "block/title"))) in
              Db.pull_node_labels ~on_error targets (fun node_filter_labels ->
                if fresh () then begin
                  commit_watch ();
                  finish (fun s ->
                    let table_offset = Option.map (fun _ -> table_offset) table_rows in
                    let data, edited_row = V.reconcile_table_order s ~table_offset data in
                    let all_props =
                      if s.V.props_loaded && Option.is_some property_idents
                      then s.V.all_props else all_props in
                    { s with V.data; edited_row; blocks; list_models; columns; asset_class; all_props
                    ; table_offset; node_filter_labels
                    ; props_loaded = state.V.props_loaded
                                     || (table_rows = None && not (ref_kind inst)
                                         && property_idents = None)
                    ; loading = false; view_error = None
                    ; items_count; fetch_limit = limit; ref_pages_count; query_idents })
                    collapse
                end)
          | _ -> ()
        in
        let finally =
          if ref_kind inst then
            let ticket = ref_begin inst in
            fun () -> ref_end inst ticket
          else fun () -> ()
        in
        let blocks_loaded blocks list_models collapse =
          watch_loaded_blocks inst blocks list_models;
          blocks_ready := Some (blocks, list_models, collapse);
          commit () in
        (match data, table_rows with
         | Wr.VFlat { previews; _ }, Some (W.Array _) ->
             (* All Pages columns are fixed and need no property schema. *)
             columns_ready := Some (state.V.all_props, false,
                                     Views_table.build_columns ~state inst []);
             blocks_loaded previews (Hashtbl.create 0) no_collapse
         | _ ->
             let row_uuids, uuids, breadcrumb_uuids =
               if ref_kind inst then
                 let window = Wr.row_window data ~start:0 ~stop:limit in
                 window.Wr.rows, window.Wr.rows @ window.Wr.headers, window.Wr.breadcrumbs
               else
                 let rows = row_uuids_of window in
                 let headers = match data with
                   | Wr.VGrouped gs ->
                       List.filter_map (fun g -> Wr.group_value_uuid g.Wr.gv) gs
                   | Wr.VGroupedList gs ->
                       List.filter_map (fun g -> Wr.group_value_uuid g.Wr.glv) gs
                   | _ -> [] in
                 rows, rows @ Views_query.collect_uuids state.V.query_view headers, []
             in
             let metadata = match inst.V.kind with
               | V.KTagPage _ | V.KPropertyPage _ -> state.V.display_type <> "table"
               | V.KQuery _ when not state.V.is_advanced
                                  && state.V.query_view = None && state.V.display_type = "table" ->
                   List.mem "block.temp/refs-count" query_idents
               | _ -> true in
             let uuids =
               match state.V.data with
               | Wr.VFlat previous when row_offset > 0 ->
                   (* Advancing the window invalidates any outstanding hydration
                      of the old prefix. Carry its missing rows into this fetch. *)
                   List.filter (fun id -> not (Hashtbl.mem state.V.blocks id)) previous.rows @ uuids
               | _ -> uuids
             in
             hydrate_metadata := metadata;
             let effective_visible_rows =
               match visible_rows, inst.V.kind, data with
               | Some limit, _, _ -> Some limit
               | None, (V.KQuery _ | V.KTagPage _ | V.KPropertyPage _), Wr.VFlat _
                 when state.V.display_type = "table" && state.V.query_view = None
                      && List.length uuids > 24 ->
                   Some 24
               | _ -> None
             in
             hydrate_batch := effective_visible_rows;
             let uuids = match effective_visible_rows, data with
               | Some limit, Wr.VFlat _
                 when state.V.display_type = "table" && state.V.query_view = None ->
                   remaining_rows := List.drop limit uuids;
                   List.take limit uuids
               | _ -> uuids in
             fetch_blocks ~merge:(row_offset > 0) ~metadata ~fresh ~on_error ~finally
               state ~list_row_uuids:row_uuids ~breadcrumb_uuids uuids blocks_loaded;
             let columns_loaded all_props ~asset_class props =
               if asset_class then load_pdf_annotation_index inst ~fresh;
               let state = { state with V.query_idents; all_props; asset_class } in
               let columns = Views_table.build_columns ~state inst props in
               columns_ready := Some (all_props, asset_class, columns);
               commit ()
             in
             if ref_kind inst then
               (* Reference views have fixed columns. Their first window does
                  not need the graph's property catalog. *)
               columns_loaded state.V.all_props ~asset_class:false []
             else if row_offset > 0 && state.V.columns <> [] then begin
               columns_ready := Some (state.V.all_props, state.V.asset_class, state.V.columns);
               commit ()
             end else match inst.V.kind with
               | V.KTagPage _ ->
                   (* Class object views get column definitions from the class. *)
                   fetch_column_properties ?asset_class:known_asset_class inst ~fresh ~on_error
                     state.V.all_props (columns_loaded state.V.all_props)
               | _ ->
                   let reload = match inst.V.kind with V.KPropertyPage _ -> true | _ -> false in
                   fetch_props ?idents:property_idents state ~reload ~fresh ~on_error (fun all_props ->
                     fetch_column_properties inst ~fresh ~on_error all_props
                       (columns_loaded all_props)))
  in
  if built_in then begin
    let repo = Db.repo () in
    let load_rows entities =
      if not (fresh ()) then Js.Promise.resolve () else
      let fields = match ctx with W.Map fields -> fields | _ -> assert false in
      let fields = List.filter_map (fun (k,v) -> match k with
        | W.Keyword "query-row-uuids" | W.Keyword "group-by-property-ident" -> None
        | W.Keyword "feature-type" -> Some (W.kw "view-feature-type",v)
        | _ -> Some (k,v)) fields in
      let fields = (W.kw "render?",W.Bool true) ::
        (W.kw "query-entity-ids",W.Array (List.filter_map (fun entity ->
          Option.map (fun id -> W.Int id) (W.map_get_int entity "db/id")) (W.elems entities))) :: fields in
      let* data = Runtime.invoke3 "thread-api/get-view-data" (W.String repo) W.Nil (W.Map fields) in
      Outliner_ops.check_loader_result data;
      if fresh () then resume (fun () -> apply (Some data));
      Js.Promise.resolve () in
    ignore ((let* entities = Runtime.invoke3 "thread-api/pull-many"
        (W.String repo) (W.String "[:db/id]")
        (W.Array (List.map (fun uuid -> W.Array [W.kw "block/uuid"; W.Uuid uuid])
          state.V.query_rows)) in
      Outliner_ops.check_loader_result entities;
      if fresh () then resume (fun () -> ignore (load_rows entities |> Db.catch_quiet ~on_error));
      Js.Promise.resolve ()) |> Db.catch_quiet ~on_error)
  end else if view_uuid = "" && (Ui_services.env_publishing ()
      || (inst.V.kind = V.KLinkedRefs && Option.is_some on_ready)
      || (match inst.V.kind with V.KTagPage _ | V.KPropertyPage _ -> true | _ -> false)) then
    let repo = Db.repo () in
    let owner_ref = match inst.V.owner with
      | W.String name -> W.Array [ W.kw "block/name"; W.String name ]
      | W.Uuid uuid -> W.Array [ W.kw "block/uuid"; W.Uuid uuid ]
      | _ -> invalid_arg "View owner must be a page name or UUID" in
    ignore ((let* owner = Runtime.invoke3 "thread-api/pull"
        (W.String repo) (W.String "[:db/id :db/ident]") owner_ref in
      Outliner_ops.check_loader_result owner;
      if not (V.fetch_fresh inst gen) then Js.Promise.resolve () else
      let known_asset_class =
        W.as_keyword (Option.value (W.get owner "db/ident") ~default:W.Nil)
        = Some "logseq.class/Asset" in
      let fields = match ctx with W.Map kvs -> kvs | _ -> assert false in
      let fields = List.map (fun (k, v) ->
        ((match k with
          | W.Keyword "feature-type" -> W.kw "view-feature-type"
          | W.Keyword "initial-row-count" -> W.kw "row-limit"
          | k -> k), v)) fields in
      let fields = (W.kw "render?", W.Bool true) :: fields in
      let fields = match W.get owner "db/id" with
        | Some id -> (W.kw "view-for-id", id) :: fields | None -> fields in
      let* data = Runtime.invoke3 "thread-api/get-view-data"
          (W.String repo) W.Nil (W.Map fields) in
      Outliner_ops.check_loader_result data;
      apply ~known_asset_class (Some data);
      Js.Promise.resolve ()) |> Db.catch_quiet ~on_error)
  else
    match ctx with
    | W.Map fields when V.windowed_objects inst
        && (row_offset > 0
            || Option.value (W.map_get_int ctx "initial-row-count") ~default:0
               > Wr.max_row_window) ->
        let stop = Option.get (W.map_get_int ctx "initial-row-count") in
        let fields = List.filter (fun (k, _) -> k <> W.kw "initial-row-count") fields in
        let rec fetch offset values =
          let rec batch offset remaining keys =
            if offset >= stop || remaining = 0 then offset, List.rev keys
            else
              let n = min Wr.max_row_window (stop - offset) in
              let window =
                W.Map ((W.kw "initial-row-count", W.Int n)
                       :: (W.kw "row-offset", W.Int offset) :: fields)
              in
              batch (offset + n) (remaining - 1)
                (Db.resource_view_data view_uuid window :: keys)
          in
          (* The worker accepts at most 25 resource slots per snapshot. *)
          let next, keys = batch offset 25 [] in
          Db.snapshots ~on_error keys ~f:(fun snap ->
            if fresh () then begin
              remember_watch snap keys;
              let values = List.rev_append (List.map (Db.snapshot_value snap) keys) values in
              if next < stop then fetch next values
              else
                match List.rev values with
                | first :: rest ->
                    let windows = List.filter_map (fun value ->
                      match value with
                      | Some v when W.get v "error" = None -> Some (Wr.decode_view_data v)
                      | _ -> None) rest in
                    if List.length rest = List.length windows then
                      apply ~windows first
                    else on_error ()
                | [] -> on_error ()
            end)
        in
        fetch row_offset []
    | _ -> Db.snapshots ~on_error
        ~f:(fun snap ->
          if fresh () then remember_watch snap [key];
          apply (Db.snapshot_value snap key))
        [ Db.resource_view_data view_uuid ctx ]

let load_query_results ?visible_rows ?(built_in=false) ?(resume = fun f -> f ()) ?(after = fun () -> ()) inst configure =
  let state = configure (V.get inst) in
  if state.V.query_rows <> [] then load_view_data ?visible_rows ~built_in ~resume ~configure ~after inst
  else
    let gen = !(inst.V.data_gen) in
    let fresh () = V.fetch_fresh inst gen in
    let columns = Views_table.build_columns ~state inst [] in
    let uuids = Views_query.collect_uuids state.V.query_view [] in
    let on_error () =
      if fresh () then begin
        V.update inst (fun s ->
          { (Views_query.query_error "" (configure s)) with V.loading = false });
        after ()
      end in
    fetch_blocks ~fresh ~on_error state ~list_row_uuids:[] uuids (fun blocks list_models _ ->
      resume (fun () ->
        if fresh () then begin
          V.update inst (fun s -> { (configure s) with V.blocks; list_models; columns; loading = false });
          after ()
        end))

(* Match the web caret's CSS ease-in curve, cubic-bezier(.42, 0, 1, 1).
   Solve for the time coordinate before evaluating the rotation. *)
let query_caret_progress ~from ~target elapsed =
  let duration = 100. *. abs_float (target -. from) in
  if elapsed >= duration then target
  else if elapsed <= 0. then from
  else
    let time = elapsed /. duration in
    let rec solve lo hi steps =
      let t = (lo +. hi) /. 2. in
      let y = t *. t *. (3. -. 2. *. t) in
      let x = y +. 1.26 *. t *. (1. -. t) *. (1. -. t) in
      if steps = 0 then y
      else if x < time then solve t hi (steps - 1)
      else solve lo t (steps - 1) in
    from +. (target -. from) *. solve 0. 1. 12

let query_caret_ops progress =
  let angle = progress *. Float.pi /. 2. in
  let c = cos angle and s = sin angle in
  let x u v = 8. +. c *. u -. s *. v
  and y u v = 8. +. s *. u +. c *. v in
  let move u v = Lui_paint_ops.Move_to (x u v, y u v)
  and line u v = Lui_paint_ops.Line_to (x u v, y u v)
  and curve a b d e u v =
    Lui_paint_ops.Cubic_to (x a b, y a b, x d e, y d e, x u v, y u v) in
  [fill_path ~color:"var(--ls-primary-text-color)"
     ~commands:[move (-3.) 4.; line (-3.) (-4.);
                curve (-3.) (-4.56) (-2.33) (-4.84) (-1.93) (-4.44);
                line 2.07 (-0.44); curve 2.32 (-0.2) 2.32 0.2 2.07 0.44;
                line (-1.93) 4.44; curve (-2.33) 4.84 (-3.) 4.56 (-3.) 4.; Close]]

(* The last answer of each journal query. A page that becomes a pane starts
   with it instead of a gap. *)
let answers : (string * string * string, V.vstate * bool) Hashtbl.t = Hashtbl.create 8

let configured_query ~(page : Model.page) query : t =
 Lui_elements.scoped (fun ctx ->
  let uuid = match page.Model.page_uuid with Some uuid -> uuid | None -> Ui_services.env_random_uuid () in
  let inst = V.make ~sched:ctx.Lui_ui.ui_scheduler
    ~kind:(V.KQuery {block_uuid=uuid}) ~feature:"query-result" ~owner:(W.Uuid uuid) in
  let inst = {inst with V.virtualize=false} in
  let show_breadcrumbs = W.get query "breadcrumb-show?" <> Some (W.Bool false) in
  let answer_key = Runtime.repo (), uuid, Edn.to_string query in
  let answer = if Editor_state.becoming_pane () then Hashtbl.find_opt answers answer_key else None in
  let start_collapsed = match answer with
    | Some (_, collapsed) -> collapsed
    | None -> W.get query "collapsed?" <> Some (W.Bool false) in
  let collapsed = Signal.state ctx.Lui_ui.ui_scheduler start_collapsed in
  let refresh_ref = ref (fun () -> ()) in
  let render_content = Signal.state ctx.Lui_ui.ui_scheduler (not start_collapsed) in
  let breadcrumbs = Signal.state ctx.Lui_ui.ui_scheduler V.Smap.empty in
  let breadcrumb_request = Ui_effect.request () in
  (* Each journal query owns one pending task. A refresh supersedes
     any continuation of its previous request, including a config read
     that completed after the user resumed typing. *)
  let pending = ref None and idle_timer = ref None in
  let cancel_pending () =
    pending := None;
    Option.iter Ui_services.timers_clear_timeout !idle_timer;
    idle_timer := None in
  let rec run_when_idle () =
    Option.iter Ui_services.timers_clear_timeout !idle_timer;
    idle_timer := None;
    if Ui_effect.alive ctx.Lui_ui.ui_scope then
      match Editor_state.journal_query_delay_ms () with
      | 0 ->
          let task = !pending in
          pending := None;
          Option.iter (fun f -> f ()) task
      | ms -> idle_timer := Some (Ui_services.timers_timeout run_when_idle ms) in
  let schedule task =
    if Ui_effect.alive ctx.Lui_ui.ui_scope then begin
      let start = Option.is_none !pending in
      pending := Some task;
      if start then
        ignore (Js.Promise.(resolve () |> then_ (fun () -> run_when_idle (); resolve ())))
    end in
  let resume task =
    if Option.is_none !pending && Ui_effect.alive ctx.Lui_ui.ui_scope then
      if Editor_state.journal_query_delay_ms () = 0 then task () else schedule task in
  let refresh_breadcrumbs () =
    let state = V.get inst in
    if show_breadcrumbs && not (Runtime.signal_get collapsed)
       && state.V.display_type = "list" && query_content_key state = `Table then begin
      let ticket = Ui_effect.issue breadcrumb_request in
      let current = V.current_context () in
      let fresh () =
        Ui_effect.alive ctx.Lui_ui.ui_scope && current ()
        && Ui_effect.is_current breadcrumb_request ticket in
      let rec batch n rows keys =
        match n, rows with
        | 0, _ | _, [] -> List.rev keys, rows
        | _, uuid :: rest ->
            let key = W.Array [W.kw "block-breadcrumb"; W.Uuid uuid; W.Int 16] in
            batch (n - 1) rest ((uuid, key) :: keys) in
      let rec load parents = function
        | [] ->
            Signal.set breadcrumbs parents;
            Ui_services.request_flush ()
        | rows ->
            (* The worker accepts at most 25 resource slots per snapshot. *)
            let keys, rest = batch 25 rows [] in
            Db.snapshots (List.map snd keys) ~f:(fun snap ->
              if fresh () then begin
                let parents = List.fold_left (fun acc (uuid, key) ->
                  match Db.snapshot_value snap key with
                  | Some breadcrumb ->
                      let ancestors = W.elems
                        (Option.value (W.get breadcrumb "ancestors") ~default:W.Nil) in
                      (* The first ancestor is the owning page. *)
                      (match ancestors with
                       | [] | [_] -> acc
                       | _page :: blocks ->
                           let refs = W.get breadcrumb "ref-titles" in
                           V.Smap.add uuid (Views_table.breadcrumb_blocks ~refs blocks) acc)
                  | None -> acc)
                  parents keys in
                resume (fun () -> if fresh () then load parents rest)
              end) in
      resume (fun () -> if fresh () then load V.Smap.empty (Views_table.all_row_uuids state))
    end in
  let list_row_prefix =
    if show_breadcrumbs then
      Some (fun uuid ->
        let ancestors parents = V.Smap.find_opt uuid parents in
        reactive ~equal:(fun a b -> ancestors a = ancestors b)
          (fun parents ->
            Views_table.result_breadcrumb_row ~static:true
              (Option.value (ancestors parents) ~default:[]))
          (Signal.value breadcrumbs))
    else None in
  let collapse_timer = ref None in
  let clear_collapse_timer () =
    match !collapse_timer with
    | Some id ->
        Ui_services.timers_clear_timeout id;
        collapse_timer := None
    | None -> ()
  in
  let css = Ui_services.env_css_animations () in
  let initial = if start_collapsed then 0. else 1. in
  let progress = Signal.state ctx.ui_scheduler initial in
  let caret_progress = Signal.state ctx.ui_scheduler initial in
  let animate closing =
    let from = Runtime.signal_get progress in
    let caret_from = Runtime.signal_get caret_progress in
    let target = if closing then 0. else 1. in
    let start = Ui_services.time_now () in
    let duration = 200. *. abs_float (target -. from) in
    let rec tick () =
      let elapsed = Ui_services.time_now () -. start in
      let caret = query_caret_progress ~from:caret_from ~target elapsed in
      Signal.set caret_progress caret;
      if elapsed >= duration && caret = target then begin
        collapse_timer := None;
        Signal.set progress target;
        if closing then Signal.set render_content false
      end else begin
        let t = if elapsed >= duration then 1. else elapsed /. duration in
        let eased = t *. t *. (3. -. 2. *. t) in
        Signal.set progress (from +. (target -. from) *. eased);
        collapse_timer := Some (Ui_services.timers_timeout tick 16)
      end;
      Runtime.flush ()
    in
    tick () in
  let toggle_collapsed () =
    clear_collapse_timer ();
    let next = not (Runtime.signal_get collapsed) in
    if not next then Signal.set render_content true;
    Signal.set collapsed next;
    if not next then !refresh_ref ();
    if not css then animate next
    else begin
      if next then
        collapse_timer := Some (Ui_services.timers_timeout (fun () ->
          collapse_timer := None;
          Signal.set render_content false;
          Runtime.flush ()) 200);
      Runtime.flush ()
    end
  in
  let title, title_label = match W.get query "title", W.get query "title-key" with
    | _, Some (W.Keyword key) ->
        let label = I.t key in
        let title = text ~value:label [] in
        (match W.map_get_string query "title-icon" with
         | Some name -> row ~cross:`center ~gap:4 [Icons.icon name; title]
         | None -> title), label
    | Some (W.String title), _ ->
        row ~flex_wrap:`wrap (Render_inline.parse title), title
    | Some (W.Array _ as title), _ ->
        let label = String.trim (hiccup_title_text inst title) in
        let label = if label = "" then I.t "block/untitled-query" else label in
        column ~gap:0 (hiccup_els inst title), label
    | _ ->
        let label = I.t "block/untitled-query" in
        text ~value:label [], label in
  V.update inst (fun s -> {s with V.qsrc=Edn.to_string query;is_advanced=true;
    display_type=(if W.get query "table-view?"=Some (W.Bool true) then "table" else "list");
    group_by=None});
  (* Configured journal queries supply the header count even while
     collapsed. Outliner query blocks have a separate folding lifecycle. *)
  Option.iter (fun (state, _) -> V.update inst (fun _ -> V.table_clear_selection state)) answer;
  let remember state collapsed =
    if not state.V.loading then begin
      if Hashtbl.length answers > 32 then Hashtbl.reset answers;
      Hashtbl.replace answers answer_key (state, collapsed)
    end in
  ignore (Signal.own ctx.ui_scope (Signal.subscribe ~emit_initial:false (sig_of inst)
    (fun state -> remember state (Runtime.signal_get collapsed))));
  ignore (Signal.own ctx.ui_scope (Signal.subscribe ~emit_initial:false (Signal.value collapsed)
    (fun collapsed -> remember (V.get inst) collapsed)));
  let refresh ~resume () =
    if Ui_effect.alive ctx.Lui_ui.ui_scope then begin
      Ui_services.perf_mark "query:configured-journal";
      Views_query.run ~page_title:page.page_title ~built_in:true ~resume inst
        (load_query_results ~built_in:true ~resume ~after:refresh_breadcrumbs inst)
    end in
  let refresh_now () =
    cancel_pending ();
    refresh ~resume:(fun task -> if Ui_effect.alive ctx.Lui_ui.ui_scope then task ()) () in
  let refresh_when_idle () = schedule (refresh ~resume) in
  refresh_ref := refresh_now;
  (* The same block can be edited in the journal or in several queries.
     Only the originating view bypasses idle on editor exit, including
     the continuations that fetch and publish its result rows. *)
  Editor_state.ensure ctx;
  let target = Editor_state.editing_target_sig () in
  let list_prefix = inst.V.collapse_scope ^ ":" in
  let table_scope = "view-" ^ string_of_int inst.V.id in
  let previous = ref (Signal.get target) in
  ignore (Signal.own ctx.Lui_ui.ui_scope
    (Signal.subscribe ~emit_initial:false target (fun next ->
      let exited = !previous in
      previous := next;
      match exited with
      | Some (_, scope) when scope = table_scope || String.starts_with ~prefix:list_prefix scope ->
          cancel_pending ();
          refresh ~resume:(fun task -> if Ui_effect.alive ctx.Lui_ui.ui_scope then task ()) ()
      | _ -> ())));
  let sub = Runtime.on_sync (fun _ -> refresh_when_idle ()) in
  ignore (Signal.own ctx.Lui_ui.ui_scope
    (Signal.subscribe ~emit_initial:false (Runtime.model_signal ()) (fun model ->
      if model.Model.context_revision <> !(inst.V.data_context_revision) then
        refresh_when_idle ())));
  Signal.on_dispose ctx.Lui_ui.ui_scope (fun () ->
    clear_collapse_timer ();
    cancel_pending ();
    Runtime.off_sync sub; incr inst.V.data_gen;
    Editor_state.clear_collapse_scope ~descendants:true ~scope:inst.V.collapse_scope ());
  refresh_when_idle ();
  let collapsed_sig = Signal.value collapsed in
  let arrow =
    if css then
      Ui_parts.class_signal collapsed_sig
        (fun c ->
          if c then "rotating-arrow collapsed" else "rotating-arrow not-collapsed")
        (box ~key:"query-caret-rot"
           [ icon ~key:"query-caret" ~point_size:16
               ~name:(`app "rotating-arrow")
               ~transition:"transform 100ms ease-in" [] ])
    else
      paint ~key:"query-caret" ~width:16 ~height:16
        ~ops:(reactive query_caret_ops (Signal.value caret_progress)) []
  in
  let on_press _ = toggle_collapsed () in
  let caret =
    Ui_components.with_props [ Ui_components.Prop.opacity 0.5; Ui_components.Prop.cursor `pointer ]
      (button ~key:"query-disclosure" ~variant:`ghost ~text:"" ~label:title_label
         ~style:(Slot_style.make ~cursor:`pointer ~hover_opacity:1.
                   ~hover_background:"transparent"
                   ~focus_shadow:"inset 0 0 0 2px var(--ls-primary-text-color)" ())
         ~foreground:"var(--ls-primary-text-color)"
         ~style_class:"ls-foldable-title-control block-control"
         ~width:22 ~height:22 ~padding:2 ~margin_top:1 ~margin_left:(-27)
         ~on_press:toggle_collapsed [ box ~key:"ch" [ arrow ] ])
  in
  let header =
    row ~style_class:"ls-foldable-title content" ~cross:`center ~gap:4
      (* The gutter sits outside the heading hit area on native. Keep the
         press targets as siblings so a web click only toggles once. *)
      [ caret
      ; Ui_parts.pressable ~on_press
          (row ~style_class:"foldable-title custom-query-title" ~grow:1.
             [ (row ~cross:`center ~min_height:24 ~grow:1.
                 ~style_class:"ls-foldable-header"
                 [ column ~style_class:"title-text" ~width:0 ~min_width:0 ~grow:1. [ title ]
                 ; row ~shrink:0. ~margin_left:8
                     [ Ui_components.with_props [ Ui_components.Prop.opacity 0.6 ]
                         (text ~style_class:"results-count" ~font_size:"0.875rem"
                            ~height:24 ~line_height:"20px" ~white_space:`nowrap
                            ~value:
                              (reactive
                                 (fun s ->
                                   I.result_count
                                     (List.length s.V.query_rows + List.length s.V.query_scalar_rows))
                                 (sig_of inst))
                            []) ] ])
             ]) ]
  in
  let content = if_ ~test:(Signal.value render_content)
      (column ~style_class:"custom-query-results" ~margin_left:4 ~margin_top:4
         [ reactive ~equal:body_eq
             (fun s ->
               match query_content_key s with
               | `Table -> Views_table.result_el ?list_row_prefix inst s
               | _ -> query_content inst s)
             (sig_of inst) ]) in
  let results =
    if css then
      Ui_parts.class_signal collapsed_sig
        (fun c -> "ls-foldable-content" ^ if c then " is-collapsed" else "")
        (box ~key:"query-fold" ~grow:1.
           ~transition:"grid-template-rows 0.2s ease-in-out"
           [ box ~key:"query-fold-inner" ~style_class:"ls-foldable-content-inner"
               ~transition:"opacity 0.2s ease-in-out, transform 0.2s ease-in-out"
               [content] ])
    else
      (* Clip the measured, non-shrinking body. Only the clip and opacity
         change during motion, so result editors keep their identity. *)
      let height = Signal.state ctx.ui_scheduler 0 in
      let measure (frame : Lui_event_payloads.frame) =
        let h = int_of_float (ceil frame.height) in
        if Runtime.signal_get height <> h then Signal.set height h in
      let body =
        Ui_components.with_props
          [ Ui_components.Prop.position `absolute; Ui_components.Prop.inset_top 0.
          ; Ui_components.Prop.inset_left 0.; Ui_components.Prop.inset_right 0. ]
          (column ~key:"query-fold-inner" ~on_frame:measure [content]) in
      Ui_parts.int_prop Lui_protocol.HeightValue
        ~value:(reactive (fun h t -> int_of_float (Float.round (float h *. t)))
          (Signal.value height) (Signal.value progress))
        (Ui_parts.float_prop Lui_protocol.Opacity ~value:(reactive Fun.id (Signal.value progress))
           (Ui_components.with_props [Ui_components.Prop.overflow `hidden]
              (column ~key:"query-fold" [body])))
  in
  (* the shell waits for a first answer like Master: an empty query
     disappears instead of offering a caret to nothing, and primed or
     eagerly-fetched queries carry their rows in the first frame *)
  (if_ ~test:(reactive (fun s -> s.V.query_error<>None || s.V.query_rows<>[]
          || s.V.query_scalar_rows<>[]) (sig_of inst))
     (column ~style_class:"custom-query" ~min_width:0 ~gap:0 ~margin_left:2
        [ header; results ])))

let query_source inst =
  let pending = !(inst.V.pending_query_source) in
  pending, Option.value pending ~default:(V.get inst).V.qsrc

let run_query ?visible_rows ?(configure = Fun.id) ?(after = fun () -> ()) inst =
  let pending, source = query_source inst in
  Views_query.run ~source inst (fun results ->
    load_query_results ?visible_rows inst
      ~after:(fun () ->
        if !(inst.V.pending_query_source) = pending then
          inst.V.pending_query_source := None;
        after ())
      (fun s -> results { (configure s) with V.qsrc = source }))

let refresh ?visible_rows ?(after = fun () -> ()) inst =
  match inst.V.kind with
  | V.KQuery _ ->
      (* keep stale results visible during a refetch — only show the
         spinner when there is nothing rendered yet *)
      if (V.get inst).V.query_rows = [] then
        V.update inst (fun s -> { s with V.loading = true });
      Views_query.refresh_block inst (fun () -> run_query ?visible_rows ~after inst)
  | _ ->
      V.update inst (fun s -> { s with V.loading = true });
      (match inst.V.kind with
       | V.KLinkedRefs -> Views_head.load_ref_filters inst
       | _ -> ());
      load_view_data inst

(* ---------- view selection / CRUD ---------- *)

let select_view inst v =
  let configure s = V.table_clear_selection (V.apply_view_entity s v) in
  match inst.V.kind with
  | V.KQuery _ -> run_query ~configure inst
  | _ -> load_view_data inst ~selecting:true ~configure

let rec load_views ?(on_error = fun () -> ()) ?(retry_missing = true) inst ~on_done =
  let gen = V.new_fetch inst in
  V.clear_catalog_watch inst;
  let fail () =
    if V.fetch_fresh inst gen then begin
      fail_view inst gen ();
      on_error ()
    end in
  let key = Db.key_views inst.V.owner inst.V.feature in
  Db.snapshots
    ~on_error:fail
    ~f:(fun snap ->
      if V.fetch_fresh inst gen then begin
      let watch_keys, watch_all = Wr.snapshot_slot_watch snap key in
      match Db.snapshot_value snap key with
      | Some (W.Array uuids) | Some (W.List uuids) -> (
          let us = List.map (fun uuid ->
              match W.as_uuid uuid with
              | Some uuid -> uuid
              | None -> invalid_arg "Invalid view catalog UUID") uuids in
          let accept ents =
            if V.fetch_fresh inst gen then begin
              (* get_blocks order is storage order — tabs follow the
                 resource's uuid order (cljs view-uuids), which also picks
                 the default view (first tab) *)
              let by_uuid = Hashtbl.create (List.length us) in
              List.iter
                (fun e ->
                  match Wr.decode_view_ent e with
                  | Some v -> Hashtbl.replace by_uuid v.Wr.vu v
                  | None -> ())
                ents;
              if not (List.for_all (Hashtbl.mem by_uuid) us) then begin
                if retry_missing then
                  (* The catalog snapshot and entity fetch are separate worker
                     calls. A concurrently deleted view can legitimately be
                     missing only in the second snapshot; reload once so the
                     catalog is read after that deletion commits. *)
                  load_views ~on_error ~retry_missing:false inst ~on_done
                else invalid_arg "Incomplete view catalog entities"
              end else begin
                V.update inst (fun s ->
                    { s with
                      V.views = List.filter_map (Hashtbl.find_opt by_uuid) us
                    });
                V.set_catalog_watch inst watch_keys watch_all;
                if V.fetch_fresh inst gen then on_done ()
              end end
          in
          if us = [] then accept []
          else Db.get_blocks us ~on_error:fail accept)
      | _ -> fail ()
      end)
    [ Db.resource_views inst.V.owner inst.V.feature ]

(* resolve the uuid of the owner page/entity behind inst.owner — f
   gets None when the page is absent (cljs all_pages gates the view on
   [:page-identity views-page-name] and renders nothing when missing) *)
let owner_uuid inst ~on_error f =
  match inst.V.owner with
  | W.Uuid u -> f (Some u)
  | W.String name -> (
      let key = Db.key_page_identity name in
      Db.snapshots
        ~on_error
        ~f:(fun snap ->
          match Db.snapshot_value snap key with
          | Some (W.Uuid u) -> f (Some u)
          | _ -> f None)
        [ Db.res key ])
  | _ -> f None

(* cljs create-view! parents view blocks under the shared $$$views page
   (common-config/views-page-name) and skips the insert when that page
   cannot be resolved *)
let views_page_uuid ~on_error f =
  let key = Db.key_page_identity "$$$views" in
  Db.snapshots
    ~on_error
    ~f:(fun snap ->
      match Db.snapshot_value snap key with
      | Some (W.Uuid u) -> f (Some u)
      | _ -> f None)
    [ Db.res key ]

let create_view ~title ~uuid inst ~after =
  let gen = !(inst.V.data_gen) in
  let current () = V.fetch_fresh inst gen in
  let on_error = fail_view inst gen in
  owner_uuid inst ~on_error (function
    | _ when not (current ()) -> ()
    | Some ouuid ->
        views_page_uuid ~on_error (function
          | _ when not (current ()) -> ()
          | Some vpuuid ->
              Db.insert_view_block ~current ~on_error ~title ~uuid ~page_uuid:vpuuid
                ~owner_uuid:ouuid ~feature_type:inst.V.feature
                ~after:(fun () ->
                  load_views inst ~on_done:(fun () -> after ())) ()
          | None -> ())
    | None -> ())

(* Anchor both directions at submission time. Looking up the views page
   asynchronously would let a later move overtake a move to the front. *)
let move_view inst uuid to_index =
  match V.move_view (V.get inst).V.views ~uuid ~to_index with
  | None -> ()
  | Some (order, placement) ->
      let current = V.current_context () in
      let reload () =
        if current () then load_views inst ~on_done:(fun () -> refresh inst) in
      let op = match placement with
        | V.Before target -> Outliner_ops.move_blocks_before [ uuid ] target
        | V.After target -> Outliner_ops.move_blocks [ uuid ] target ~sibling:true in
      V.update inst (fun s -> { s with V.views = order });
      (let* result = Outliner_ops.apply_result [ op ] in
       if result = None then reload ();
       Js.Promise.resolve ())
      |> Db.catch_quiet ~on_error:reload |> ignore

(* auto-create the default "All" view (cljs create-view! auto-triggered?);
   when the owner or $$$views page cannot be resolved the view settles
   into its empty state instead of staying on Loading *)
let empty_linked_refs s =
  {s with V.loading=false; items_count=0; data=Wr.VGroupedList []; view_error=None}

let ensure_default_view_impl ?on_ready ?(defer_creation=false) ?(persist_only=false) inst =
  let gen = !(inst.V.data_gen) in
  let current () = V.fetch_fresh inst gen in
  let settle f =
    V.update inst f;
    match on_ready with
    | Some ready -> ready (V.get inst, (fun ~current:_ -> ()), None)
    | None -> kick_page_extras inst
  in
  let on_error () =
    if current () then
      settle (fun s -> { s with V.loading = false; view_error = Some "" })
  in
  let load () =
    match on_ready with
    | Some ready -> load_view_data ~on_ready:ready inst
    | None when inst.V.kind = V.KLinkedRefs && not (V.get inst).V.loading ->
        (* Keep prepared rows visible as the persisted view takes over. *)
        Views_head.load_ref_filters inst;
        load_view_data inst
    | None -> refresh inst
  in
  let select ?created v =
    V.update inst (fun s -> V.table_clear_selection (V.apply_view_entity s v));
    if not persist_only || created <> Some v.Wr.vu then load ()
  in
  match (V.get inst).V.views with
  | v :: _ -> select v
  | [] when Ui_services.env_publishing () -> load ()
  | [] ->
      owner_uuid inst ~on_error (function
        | _ when not (current ()) -> ()
        | Some ouuid ->
            let create () =
            let uuid =
              Db.gen_view_uuid ~owner:ouuid ~feature_type:inst.V.feature
            in
            views_page_uuid ~on_error (function
              | _ when not (current ()) -> ()
              | Some vpuuid ->
                  Db.insert_view_block ~current ~on_error ~title:(default_view_title inst)
                    ~uuid ~page_uuid:vpuuid
                    ~owner_uuid:ouuid ~feature_type:inst.V.feature
                    ~after:(fun () ->
                      load_views inst ~on_error:(fun () -> settle Fun.id) ~on_done:(fun () ->
                          match (V.get inst).V.views with
                          | v :: _ -> select ~created:uuid v
                          | [] ->
                              V.update inst
                                (fun s -> { s with V.view_uuid = uuid });
                              if not persist_only then load ())) ()
              | None ->
                  settle (fun s -> { s with V.loading = false }))
            in
            if inst.V.kind = V.KLinkedRefs then
              let key = Db.key_ref_count ouuid in
              let cache = Db.Journal_refs.table (Runtime.repo ()) in
              Db.snapshots ~on_error [Db.res key] ~f:(fun snap ->
                if current () then
                  match Db.snapshot_value snap key with
                  | Some (W.Int count) when count > 0 && defer_creation ->
                      (* Match the default list created by insert_view_block without
                         writing a view for every date in the preload window. *)
                      load_view_data ?on_ready inst ~configure:(fun s ->
                        {s with V.display_type="list"; group_by=Some "block/page"; sorting=V.default_sorting})
                  | Some (W.Int count) when count > 0 -> create ()
                  | Some (W.Int 0) ->
                      Db.Journal_refs.remember cache ouuid Empty_catalog_and_no_refs;
                      settle empty_linked_refs
                  | _ -> invalid_arg "Missing linked-reference count before default view creation")
            else if defer_creation then
              load_view_data ?on_ready inst ~configure:(fun s ->
                { s with V.display_type = "table"; sorting = V.default_sorting })
            else create ()
        | None -> settle (fun s -> { s with V.loading = false }))

let ensure_default_view ?on_ready ?defer_creation inst =
  ensure_default_view_impl ?on_ready ?defer_creation inst

(* ---------- actions ---------- *)

(* cljs view-tab menu: Rename is a dropdown-menu-sub whose sub-content
   holds a block-container title editor (inline rename). The head mounts
   the returned box as MCustom inside the Rename MSub; the popup layer
   focuses the input when the sub-content opens. *)
let rename_editor_box inst (v : Wr.view_ent) =
  let value = Signal.state (Signal.signal_owner (sig_of inst)) v.Wr.vtitle in
  let has_edits () = Signal.get_state value <> v.Wr.vtitle in
  let commit () =
    let title = Signal.get_state value in
    P.close_all ();
    Db.save_block_title v.Wr.vu title (fun () ->
        load_views inst ~on_done:(fun () -> refresh inst))
  in
  let input_id = "view-rename-" ^ v.Wr.vu in
  let focus_input () =
    Option.iter (fun el -> el.Ui_services.focus ()) (Ui_services.dom_by_id input_id)
  in
  Lui_elements.scoped (fun ctx ->
    Signal.on_dispose ctx.Lui_ui.ui_scope (fun () -> Signal.set value v.Wr.vtitle);
    column ~style_class:"block-title-wrap" ~width:144 ~padding:0 ~cross:`stretch
    [ Ui_components.with_props
        [ Ui_components.Prop.font_size "0.875rem"
        ; Ui_components.Prop.focus_shadow "none" ]
        (Ui_components.input ~accessibility_identifier:input_id
           ~width:144 ~height:24
           ~padding_horizontal:6 ~padding_vertical:2 ~corner_radius:4
           ~background:"transparent" ~border_width:0
           ~placeholder:(I.t "view/new-view")
           ~text:(reactive Fun.id (Signal.value value)) ~autofocus:true
           ~on_appear:(fun _ -> focus_input ())
           ~foreground:"hsl(var(--popover-foreground))"
           ~on_input:(function
             | s -> Signal.set value s)
           ~on_submit:(fun _ -> commit ()) []) ]), has_edits

let export_rows_wire (data : Wr.view_data) : W.t =
  W.Array (List.map (fun uuid -> W.Uuid uuid) (dedupe_uuids (row_uuids_of data)))

let copy_view_nodes_export (data : Wr.view_data) =
  let open Promise_ext in
  ignore
    ((let* result =
        Runtime.invoke2 "thread-api/export-edn" (W.String (Db.repo ()))
          (W.Map
             [ (W.kw "export-type", W.Keyword "view-nodes")
             ; (W.kw "rows", export_rows_wire data) ])
      in
      match W.get result "export-edn-error" with
      | Some error ->
          Toast.error (Wr.prop_text error);
          Js.Promise.resolve ()
      | None ->
          let text = Edn.pretty result in
          ignore
            (Ui_task.catch
               (Ui_task.bind (Ui_services.clipboard_write_text text) (fun () ->
                    Runtime.send
                      (A.Toast_push
                         { M.toast_id = 0; toast_key = None
                         ; toast_text = (I.t "export/view-nodes-data-copied")
                         ; toast_kind = "success"; toast_code = None
                         ; toast_duration = None });
                    Ui_task.resolve ()))
               (fun error ->
                  Ui_services.log_error_message
                    ("[views] export EDN clipboard write failed: " ^ Printexc.to_string error);
                  Ui_task.resolve ()));
          Js.Promise.resolve ())
     |> Js.Promise.catch (fun error ->
       Ui_services.log_error ("[views] export EDN failed", error);
       Toast.error (I.t "export/error-unexpected");
       Js.Promise.resolve ()))

(* Next reference window. A worker that ignored row-limit left every
   uuid in [data]; slice that locally. A windowed worker returned only
   the prefix, so ask for a larger initial-row-count. Skips while a
   batch is in flight or the current prefix is not in [blocks], so
   virt-end cannot stack fetches. *)
let load_more_refs inst =
  let s = V.get inst in
  let decoded = Wr.row_count s.V.data in
  let total =
    if s.V.items_count > decoded then s.V.items_count else decoded
  in
  if s.V.fetch_limit <= 0 || s.V.fetch_limit >= total || ref_busy inst then
    ()
  else if decoded > s.V.fetch_limit then
    let have = Wr.row_window s.V.data ~start:0 ~stop:s.V.fetch_limit in
    if not (List.for_all (fun u -> Hashtbl.mem s.V.blocks u) have.Wr.rows)
    then ()
    else
      let stop = min total (s.V.fetch_limit + Wr.ref_window) in
      let gen = !(inst.V.data_gen) in
      let ticket = ref_begin inst in
      let next = Wr.row_window s.V.data ~start:s.V.fetch_limit ~stop in
      let uuids = dedupe_uuids (next.Wr.rows @ next.Wr.headers) in
      let fresh () = V.fetch_fresh inst gen in
      load_blocks ~merge:true ~fresh ~list_row_uuids:next.Wr.rows
        ~breadcrumb_uuids:next.Wr.breadcrumbs ~fetch_limit:stop
        ~finally:(fun () -> ref_end inst ticket) inst uuids ignore
  else
    let stop = min total (s.V.fetch_limit + Wr.ref_window) in
    load_view_data ~fetch_limit:stop inst

(* Append a bounded window when its last child nears the viewport.
   Each request hydrates only the new rows. *)
let load_more_rows inst =
  if Option.exists (V.fetch_fresh inst) !(inst.V.pending_data) then ()
  else if ref_kind inst then load_more_refs inst
  else
    let state = V.get inst in
    match state.V.data with
    | Wr.VFlat { rows; count; _ } when V.more_object_rows inst state.V.data ->
        let row_offset = List.length rows in
        let limit = min count (row_offset + min row_offset Wr.max_row_window) in
        if state.V.view_uuid = "" then
          load_view_data ~fetch_limit:limit inst
        else load_view_data ~fetch_limit:limit ~row_offset inst
    | _ -> ()

(* Fetch the unwindowed resource for destructive actions without replacing
   the visible prefix or hydrating the entire graph into the viewport. *)
let ensure_full_action_rows inst on_done =
  let context_revision = (Runtime.model ()).Model.context_revision in
  let repo = Db.repo () in
  let route = Runtime.route () in
  let gen = !(inst.V.data_gen) in
  let view_uuid = (V.get inst).V.view_uuid in
  let full_ctx () =
    match V.ctx_of inst with
    | W.Map fields ->
        W.Map
          (List.filter
             (fun (key, _) ->
               key <> W.kw "initial-row-count" && key <> W.kw "all-pages-table?"
               && key <> W.kw "pinned-row") fields)
    | _ -> invalid_arg "View context must be a map"
  in
  let ctx = full_ctx () in
  let fresh () =
    (Runtime.model ()).Model.context_revision = context_revision
    && Db.repo () = repo && Runtime.route () = route
    && V.fetch_fresh inst gen
    && (V.get inst).V.view_uuid = view_uuid
    && full_ctx () = ctx
  in
  let settled = ref false in
  let finish result =
    if not !settled then begin
      settled := true;
      on_done (if fresh () then result else Error "View context changed")
    end
  in
  if view_uuid = "" then finish (Error "No selected view")
  else
    let key = Db.key_view_data view_uuid ctx in
    let fetch () = Db.snapshots
      ~on_error:(fun () -> finish (Error "Full view data is unavailable"))
      ~f:(fun snap ->
        if not (fresh ()) then finish (Error "View context changed")
        else
          match Db.snapshot_value snap key with
          | None -> finish (Error "Full view data is unavailable")
          | Some (W.Map _ as wire) ->
              (match W.get wire "error" with
               | Some error ->
                   finish (Error (Option.value
                     (Views_query.error_message error)
                     ~default:"Full view data is unavailable"))
               | None ->
                   (try
                      let expected = match W.map_get_int wire "count" with
                        | Some count when count >= 0 -> count
                        | _ -> invalid_arg "Invalid full view-data count" in
                      let entries key value = match W.get value key with
                        | Some (W.Array entries | W.List entries) -> entries
                        | _ -> invalid_arg "Invalid full view-data rows" in
                      let check_rows value =
                        List.iter (fun row ->
                          if W.as_uuid row = None then
                            invalid_arg "Invalid full view-data row")
                          (entries "rows" value) in
                      (match W.get wire "partition" with
                       | Some (W.Keyword "grouped") ->
                           List.iter check_rows (entries "groups" wire)
                       | Some (W.Keyword "grouped-list") ->
                           List.iter (fun group ->
                             List.iter (fun part ->
                               if W.map_get_uuid part "breadcrumb-uuid" = None then
                                 invalid_arg "Invalid full view-data partition";
                               check_rows part) (entries "partitions" group))
                             (entries "groups" wire)
                       | Some (W.Keyword "flat") | None -> check_rows wire
                       | _ -> invalid_arg "Invalid full view-data partition");
                      let data = Wr.decode_view_data wire in
                      let actual = List.length (row_uuids_of data) in
                      if expected > actual then
                        finish (Error "Full view data is incomplete")
                      else finish (Ok data)
                    with e ->
                      Ui_services.log_error ("full view-data decode failed", e);
                      finish (Error "Full view data is invalid")))
          | Some _ -> finish (Error "Full view data is invalid"))
      [ Db.resource_view_data view_uuid ctx ]
    in
    try fetch () with e ->
      Ui_services.log_error ("full view-data request failed", e);
      finish (Error "Full view data is unavailable")

let export_edn inst =
  ensure_full_action_rows inst (function
    | Ok data -> copy_view_nodes_export data
    | Error message ->
        Ui_services.log_error_message ("[views] full export rows unavailable: " ^ message);
        Toast.error (I.t "view/error"))

let add_new_object ?title inst =
  let repo = Db.repo () in
  let same_context = V.current_view inst in
  let on_error () =
    if same_context () then
      Option.iter (fun draft ->
        V.update inst (fun s ->
          match s.V.new_row_title with
          | None | Some "" -> {s with V.new_row_title = Some draft}
          | Some _ -> s)) title in
  let insert owner_uuid ~tags ~props =
    if same_context () then
      let uuid = Ui_services.env_random_uuid () in
      Db.insert_object_block ~on_error ~uuid ~page_uuid:owner_uuid
        ~title:(Option.value title ~default:"") ~tags ~props (fun _ ->
        if same_context () then
          match title with
          | None ->
              (* Open the editor even when refreshing the table fails. *)
              Layout_state.open_beside ~edit:true uuid;
              (try refresh inst with _ -> ())
          | Some _ ->
              load_view_data inst ~after:(fun () ->
                let s = V.get inst in
                if same_context () && s.V.view_error = None
                   && (s.V.filters <> [] || String.trim s.V.input <> "")
                   && not (List.mem uuid (row_uuids_of s.V.data)) then begin
                  (* A partial page cannot tell us whether the new row matches. *)
                  Toast.success (if V.more_object_rows inst s.V.data
                    then I.t "view.table/row-added"
                    else I.t "view.table/row-outside-results");
                  Layout_state.open_beside uuid
                end))
  in
  match inst.V.kind with
  | V.KTagPage _ when (V.get inst).V.asset_class ->
      (* cljs objects.cljs: Asset + New opens the file picker and
         uploads; do not mint an empty untitled Asset node. *)
      Editor_actions.trigger_asset_upload ()
  | V.KTagPage owner_uuid -> insert owner_uuid ~tags:[owner_uuid] ~props:[]
  | V.KPropertyPage owner_uuid ->
      ignore ((let* property = Runtime.invoke3 "thread-api/pull"
          (W.String repo) (W.String "[:db/ident :logseq.property/type]")
          (W.Array [W.kw "block/uuid";W.Uuid owner_uuid]) in
        let ident = Option.get (W.get property "db/ident") in
        let* value =
          if W.get property "logseq.property/type" = Some (W.Keyword "checkbox") then
            Js.Promise.resolve (W.Bool false)
          else
            let* placeholder = Runtime.invoke3 "thread-api/pull"
              (W.String repo) (W.String "[:db/id]")
              (W.Keyword "logseq.property/empty-placeholder") in
            Js.Promise.resolve (W.Int (Option.get (W.map_get_int placeholder "db/id")))
        in
        insert owner_uuid ~tags:[] ~props:[ident,value];
        Js.Promise.resolve ()) |> Db.catch_write ~on_error)
  | _ -> ()

let install_ops () =
  V.install_ops
    { V.o_refresh = refresh
    ; o_select_view = select_view
    ; o_reconfigure =
        (fun inst configure persist ->
          let ticket = Ui_effect.issue inst.V.reconfigure_request in
          let same_view = V.current_view inst in
          let current () =
            same_view () && Ui_effect.is_current inst.V.reconfigure_request ticket
            && not (Option.exists (V.fetch_fresh inst) !(inst.V.pending_selection))
          in
          let previous = V.get inst in
          persist ~current ~previous (configure previous) (fun () ->
            if current () then
              match inst.V.kind with
              | V.KQuery _ -> run_query ~configure inst
              | _ -> load_view_data ~configure inst))
    ; o_refresh_src =
        (fun inst src ->
          inst.V.pending_query_source := Some src;
          run_query inst)
    ; o_create_view =
        (fun inst ~on_created ->
          let uuid = Ui_services.env_random_uuid () in
          create_view ~title:"" ~uuid inst ~after:(fun () ->
              match
                List.find_opt (fun v -> v.Wr.vu = uuid) (V.get inst).V.views
              with
              | Some v -> select_view inst v; on_created v
              | None -> refresh inst))
    ; o_move_view = move_view
    ; o_rename_box = rename_editor_box
    ; o_export = export_edn
    ; o_add_object = add_new_object
    ; o_title_of_uuid = title_of_uuid
    ; o_load_more = load_more_rows
    ; o_full_action_rows = ensure_full_action_rows
    }

(* ---------- mount ---------- *)

(* Keep results for distinct embed host pages separate. Placements with
   the same context share their source editor and function macro results. *)
(* A primed query is not live until it mounts, so it cannot observe database
   changes itself. Its first mount reuses the result only when none arrived. *)
let view_data_revision = ref 0
let primed_queries : (int, int) Hashtbl.t = Hashtbl.create 8

let take_primed inst =
  let revision = Hashtbl.find_opt primed_queries inst.V.id in
  Hashtbl.remove primed_queries inst.V.id;
  revision = Some !view_data_revision

let query_insts : (string * string * string option, V.inst) Hashtbl.t = Hashtbl.create 8

(* Currently-mounted instances are refreshed on sync-db-changes.
   Queries stay registered until their last view unmounts. *)
let live : (int, V.inst) Hashtbl.t = Hashtbl.create 16

let query_inst ?page_title ~sched ~kind ~owner block_uuid =
  let key = Runtime.repo (), block_uuid, page_title in
  match Hashtbl.find_opt query_insts key with
  | Some inst ->
      if !(inst.V.data_context_revision) <>
          (Runtime.model ()).Model.context_revision then begin
        incr inst.V.data_gen;
        Signal.set inst.V.st (V.table_clear_selection (V.get inst));
        Option.iter (fun state -> Signal.set state.V.results W.Nil) inst.V.query_functions
      end;
      (inst, false)
  | None ->
      let inst =
        { (V.make ~sched ~kind ~feature:(feature_of_kind kind) ~owner) with
          V.query_host_page_title = page_title }
      in
      Hashtbl.replace query_insts key inst;
      (* staged, not flushed — V.update flushes, and a flush inside
         the element mount corrupts the pending op stream *)
      Signal.set inst.V.st
        { (V.get inst) with
          V.is_advanced =
            (let t = String.trim (V.get inst).V.qsrc in
             String.length t > 0 && t.[0] = '{')
        ; view_uuid = block_uuid
        };
      (inst, true)

let watch_function ?page_title context ~owner expression =
  let inst, _ = query_inst ?page_title ~sched:context.Lui_ui.ui_scheduler
      ~kind:(V.KQuery { block_uuid = owner }) ~owner:(W.Uuid owner) owner in
  Views_query.watch_function context inst expression

let query_title_owners : (int, int) Hashtbl.t = Hashtbl.create 8

(* Settings stay above the independently foldable results. Mount the
   source editor once per editing session so live results never steal focus. *)
let query_settings_on_page ~page_title ~block_uuid : t =
  scoped (fun ctx ->
    let inst, _ = query_inst ?page_title ~sched:ctx.Lui_ui.ui_scheduler
        ~kind:(V.KQuery { block_uuid }) ~owner:(W.Uuid block_uuid) block_uuid in
    let settings editor_ctx =
      let state = V.get inst in
      let advanced = state.V.is_advanced || match Views_query.parse_src_result state.V.qsrc with
        | Ok (Views_query.QDatalog _) -> true
        | _ -> false in
      if advanced then Views_query.cm_host ~advanced:true inst
      else
        let source = Signal.state editor_ctx.Lui_ui.ui_scheduler false in
        let builder _ =
          let tree = Views_builder.tree_for inst in
          let active () = Ui_effect.alive editor_ctx.Lui_ui.ui_scope
            && Views_builder.tree_for inst == tree in
          Views_builder.builder_el inst ~tree ~active in
        let same_builder a b =
          a.V.query_builder_revision = b.V.query_builder_revision
          && a.V.qsrc = b.V.qsrc && a.V.props_loaded = b.V.props_loaded
          && a.V.ref_titles = b.V.ref_titles in
        reactive (fun editing ->
          let label = if editing then I.t "query.builder/show-builder" else I.t "query.builder/edit-source" in
          column ~gap:4 ~min_width:0
            [ row ~cross:`center ~gap:4
                [ text ~foreground:"var(--ls-secondary-text-color)" ~font_size:"0.875rem" ~value:(I.t "block/set-query-label") []
                ; Ui_components.icon_button ~variant:`ghost ~size:`icon ~width:20 ~height:20
                    ~icon:(if editing then `app "filter" else `app "code")
                    ~label ~tooltip:label ~on_press:(fun _ -> Signal.set source (not editing)) [] ]
            ; (if editing then Views_query.cm_host inst
               else reactive ~equal:same_builder builder (sig_of inst)) ])
          (Signal.value source)
    in
    if_ ~test:(reactive (fun s -> s.V.query_editor_open && s.V.query_has_settings) (sig_of inst))
      (column ~key:"query-settings" ~margin_left:44 ~margin_vertical:4 ~min_width:0
         [ scoped settings ]))

(* cljs block-title-aux: a class-Query block's title row carries the
   query builder (or "Untitled query" for advanced queries) when the
   title is blank, followed by the query-setting button *)
let query_title_on_page ~page_title ~block_uuid ~(title : t option) : t =
 Lui_elements.scoped (fun ctx ->
  let kind = V.KQuery { block_uuid } in
  let inst, _ =
    query_inst ?page_title ~sched:ctx.Lui_ui.ui_scheduler ~kind
      ~owner:(W.Uuid block_uuid) block_uuid
  in
  let repo = Runtime.repo () and route = Runtime.route () in
  Hashtbl.replace query_title_owners inst.V.id
    (1 + Option.value (Hashtbl.find_opt query_title_owners inst.V.id) ~default:0);
  Signal.on_dispose ctx.Lui_ui.ui_scope (fun () ->
    let owners = Hashtbl.find query_title_owners inst.V.id in
    if owners = 1 then Hashtbl.remove query_title_owners inst.V.id
    else Hashtbl.replace query_title_owners inst.V.id (owners - 1));
  let active () = Runtime.repo () = repo && Runtime.route () = route
    && Hashtbl.mem query_title_owners inst.V.id in
  (row ~key:"query-title" ~style_class:"block-head-wrap" ~cross:`center ~gap:4 ~min_width:0
    [ (match title with
       | Some t -> t
       | None -> reactive ~equal:(fun a b ->
           a.V.query_builder_revision = b.V.query_builder_revision
           && a.V.query_editor_open = b.V.query_editor_open
           && a.V.all_props == b.V.all_props
           && body_eq a b)
           (query_builder_el inst ~active)
           (sig_of inst))
    ; (if Ui_services.env_publishing () then D.nothing
       else reactive ~equal:(fun a b -> a.V.query_editor_open = b.V.query_editor_open)
         (query_setting_el inst) (sig_of inst))
    ]))

let query_title_el ~block_uuid ~title =
  query_title_on_page ~page_title:None ~block_uuid ~title

type prepared =
  { kind : V.inst_kind
  ; owner : W.t
  ; revision : int
  ; create_on_mount : bool
  ; state : V.vstate
  ; collapse : current:(unit -> bool) -> unit
  ; restore_watches : V.inst -> unit
  ; remaining : (bool * int * string list) option
  }

let snapshot_watches (src : V.inst) (dst : V.inst) =
  dst.V.catalog_watch := !(src.V.catalog_watch);
  dst.V.resource_watch := !(src.V.resource_watch);
  Hashtbl.iter (fun uuid () -> V.watch_entity dst uuid) src.V.watch_entities

let prepare ~route ~current ~kind ~owner =
  let defer_creation =
    not (Ui_services.env_publishing ())
    && match kind with
       | V.KLinkedRefs -> on_journals route
       | V.KTagPage _ | V.KPropertyPage _ -> true
       | _ -> false
  in
  let revision = !view_data_revision in
  let inst = V.make_with_state ~staging_current:current ~sched:(Signal.scheduler ())
      ~kind ~owner ~feature:(feature_of_kind kind) (V.empty_vstate ()) in
  Js.Promise.make (fun ~resolve ~reject:_ ->
    let settled = ref false in
    let ready (state, collapse, remaining) =
      if current () && not !settled then begin
        settled := true;
        let create_on_mount =
          defer_creation && state.V.view_uuid = ""
          && (state.V.items_count > 0 || kind <> V.KLinkedRefs)
        in
        let restore_watches dst = snapshot_watches inst dst in
        resolve { kind; owner; state; collapse; restore_watches; revision; create_on_mount; remaining } [@u]
      end
    in
    load_views inst
      ~on_error:(fun () -> ready (V.get inst, (fun ~current:_ -> ()), None))
      ~on_done:(fun () -> ensure_default_view ~defer_creation ~on_ready:ready inst))

(* One handoff from the router to the destination's mounted view. *)
let route_views = ref None
(* A later batch can arrive before an earlier footer has mounted. Keep
   prepared and previously mounted footers in the same bounded cache. *)
let journal_refs = ref []

let remember_journal_refs repo view =
  let key = repo, view.owner in
  if view.revision = !view_data_revision then begin
    let remaining = List.remove_assoc key !journal_refs in
    journal_refs :=
      if view.state.V.loading || view.state.V.view_error <> None then remaining
      else List.take 32 ((key, {view with collapse=(fun ~current:_ -> ())}) :: remaining)
  end

let publish_prepared ~repo ~route views =
  let current () =
    Runtime.repo () = repo && Runtime.route () = route
  in
  if on_journals route then begin
    route_views := None;
    List.iter (fun view ->
      if view.revision = !view_data_revision then view.collapse ~current;
      remember_journal_refs repo view) views
  end else begin
    List.iter (fun view -> view.collapse ~current) views;
    route_views := Some (repo, route, views)
  end

let take_prepared ~kind ~owner =
  let model = Runtime.model () in
  match !route_views with
  | Some (repo, route, views) when repo = Runtime.repo () && route = model.Model.route ->
      let matches view = view.kind = kind && view.owner = owner in
      let found = List.find_opt matches views in
      route_views := Some (repo, route, List.filter (fun view -> not (matches view)) views);
      found
  | _ -> None

let view_with_virtualization ~page_title ~initial ~virtualize ~kind ~owner : t =
 Lui_elements.scoped (fun ctx ->
  let sched = ctx.Lui_ui.ui_scheduler in
  let repo = Runtime.repo () in
  let route = Runtime.route () in
  let revision = !view_data_revision in
  let shared_inst, fresh =
    match kind with
    | V.KQuery { block_uuid } -> query_inst ?page_title ~sched ~kind ~owner block_uuid
    | _ ->
        let state = match initial with
          | Some prepared -> prepared.state
          | None -> V.empty_vstate ()
        in
        let inst =
          V.make_with_state ~sched ~kind ~feature:(feature_of_kind kind) ~owner state
        in
        Option.iter (fun prepared -> prepared.restore_watches inst) initial;
        (inst, true)
  in
  let inst =
    { shared_inst with
      V.virtualize
    ; V.collapse_scope =
        (if fresh then shared_inst.V.collapse_scope else V.fresh_collapse_scope ())
    ; V.gallery_width = (if fresh then shared_inst.V.gallery_width else Signal.state sched 0)
    }
  in
  let remove_live () = Hashtbl.remove live inst.V.id in
  (match kind with
   | V.KQuery _ ->
       Hashtbl.replace live inst.V.id shared_inst;
       Views_query.attach_function_owner ctx.Lui_ui.ui_scope inst
         ~on_last_dispose:remove_live (fun () -> refresh inst)
   | _ -> Hashtbl.replace live inst.V.id inst);
  (* defer to post-mount: refresh flushes signals, which must not run
     while the mount is still emitting ops (a microtask, so the current
     mount + its enclosing flush settle first) *)
  Outline_viewport_state.after_attachment ctx (fun () ->
          if Ui_effect.alive ctx.Lui_ui.ui_scope && Runtime.repo () = repo then
          (match kind, initial with
           | V.KQuery _, _ ->
               (match Outline_viewport_state.fling_completion ctx with
                | Some settled when not inst.V.virtualize && (V.get inst).V.query_rows <> [] ->
                    ignore (Signal.own ctx.ui_scope
                      (Signal.subscribe settled (fun ready ->
                        if ready && Runtime.repo () = repo then refresh inst)))
                | _ -> if not (take_primed inst) then refresh inst)
           | _, Some prepared ->
               Option.iter (fun (metadata, batch, rows) ->
                 hydrate_rows ~current:(fun () -> Ui_effect.alive ctx.Lui_ui.ui_scope)
                   ~metadata ~batch inst rows) prepared.remaining;
               if (not prepared.create_on_mount) && prepared.state.V.asset_class then
                 load_pdf_annotation_index inst
                   ~fresh:(fun () ->
                     Ui_effect.alive ctx.Lui_ui.ui_scope && Runtime.repo () = repo);
               if prepared.create_on_mount then begin
                 match kind with
                 | V.KUnlinkedRefs -> (V.ops ()).V.o_create_view inst ~on_created:ignore
                 | V.KTagPage _ | V.KPropertyPage _ ->
                     load_views inst ~on_done:(fun () ->
                       ensure_default_view_impl ~persist_only:true inst)
                 | _ -> load_views inst ~on_done:(fun () -> ensure_default_view inst)
               end else if kind = V.KLinkedRefs && prepared.state.V.view_uuid <> "" then begin
                 Views_head.load_ref_filters inst;
                 kick_page_extras inst
               end
           | _, None ->
               load_views inst ~on_done:(fun () ->
                   ensure_default_view inst)));
  Signal.on_dispose ctx.Lui_ui.ui_scope (fun () ->
      Hashtbl.remove extras_once inst.V.id;
      Editor_state.clear_collapse_scope ~descendants:true ~scope:inst.V.collapse_scope ();
      match inst.V.kind with
      | V.KQuery _ -> ()
      | _ ->
          let state = V.get inst in
          if kind = V.KLinkedRefs && on_journals route
             && Runtime.repo () = repo && Runtime.route () = route
             && state.V.view_uuid <> "" then begin
            remember_journal_refs repo
              {kind; owner; revision; create_on_mount=false; state; collapse=(fun ~current:_ -> ());
               restore_watches=(fun dst -> snapshot_watches inst dst); remaining=None}
          end;
          remove_live (); incr inst.V.data_gen; Views_builder.drop_tree inst);
  (match inst.V.kind with
   | V.KQuery _ -> query_view_el inst
   | _ -> view_el inst))

(* Inside a retained row the owner is already known. Mount cached results
   in the same frame. Detached parents need an attached anchor first. *)
let attached_view ~page_title ~kind ~owner : t =
 Lui_elements.custom (fun ctx parent ->
  let anchor = Lui_elements.mount ctx ?parent (box ~display:`contents []) in
  let mount ~virtualize =
    ignore (Lui_elements.mount ctx ~parent:anchor
      (view_with_virtualization ~page_title ~initial:None ~virtualize ~kind ~owner)) in
  if Outline_viewport_state.inside_rows ctx parent then mount ~virtualize:false
  else Outline_viewport_state.after_attachment ctx (fun () ->
    mount ~virtualize:(not (Outline_viewport_state.inside_rows ctx (Some anchor))));
  anchor)

let view ~kind ~owner = attached_view ~page_title:None ~kind ~owner

(* pre-mount priming for the load pipeline: run the query through the
   shared instance cache so the first painted frame carries the results
   instead of a spinner. Bounded — a query that cannot finish (worker
   error paths never invoke the refresh continuation) must not hold the
   page load hostage; it degrades to the old pop-in. *)
let prime_query ?page_title ?visible_rows ~sched block_uuid : unit Js.Promise.t =
  let kind = V.KQuery { block_uuid } in
  let owner = W.Uuid block_uuid in
  let inst, _ = query_inst ?page_title ~sched ~kind ~owner block_uuid in
  if (V.get inst).V.query_rows <> [] then Js.Promise.resolve ()
  else
    Js.Promise.make (fun ~resolve ~reject:_ ->
      let settled = ref false in
      let settle () =
        if not !settled then begin
          settled := true;
          let unit_value = () in
          resolve unit_value [@u]
        end
      in
      ignore (Ui_services.timers_timeout settle 15);
      let revision = !view_data_revision in
      refresh ?visible_rows ~after:(fun () ->
        let s = V.get inst in
        if s.V.query_rows <> [] && s.V.query_error = None && s.V.view_error = None then
          Hashtbl.replace primed_queries inst.V.id revision;
        settle ()) inst)

let cached_table block_uuid =
  Option.bind (Hashtbl.find_opt query_insts (Runtime.repo (), block_uuid, None)) (fun inst ->
    let s = V.get inst in
    match s.V.data with
    | Wr.VFlat {rows=_::_ as rows; _} when s.display_type = "table"
        && not (V.Sset.mem "qr" s.collapsed_groups) && query_content_key s = `Table ->
        Some (inst, rows)
    | _ -> None)

let query_table_height block_uuid =
  Option.map (fun (_, rows) -> 28 + Views_table.table_height rows) (cached_table block_uuid)

let query_preview block_uuid =
  Option.map (fun (inst, _) ->
    Views_table.foldable inst ~key:"qr"
      ~title:(Views_head.render_head inst)
      ~body:(column ~margin_top:4 ~min_width:0
        [Views_head.filters_row ~margin_bottom:8 inst; Views_table.query_preview inst]))
    (cached_table block_uuid)

let query_view ?page_title block_uuid =
  attached_view ~page_title ~kind:(V.KQuery { block_uuid }) ~owner:(W.Uuid block_uuid)

(* Route placements know their row ownership before attachment. *)
let route_view ~virtualize ~kind ~owner : t =
 Lui_elements.custom (fun ctx parent ->
  let initial = match take_prepared ~kind ~owner with
    | None when kind = V.KLinkedRefs && on_journals (Runtime.route ()) ->
        let repo = Runtime.repo () in
        (match owner with
         | W.Uuid u when Db.Journal_refs.find (Db.Journal_refs.table repo) u
                         = Some Empty_catalog_and_no_refs ->
             Some {kind; owner; revision= !view_data_revision; create_on_mount=false; state=empty_linked_refs (V.empty_vstate ());
                   collapse=(fun ~current:_ -> ()); restore_watches=ignore; remaining=None}
         | _ -> List.assoc_opt (repo, owner) !journal_refs)
    | initial -> initial in
  match initial with
  | None -> Lui_elements.mount ctx ?parent (view ~kind ~owner)
  | Some _ as initial ->
      let anchor = Lui_elements.mount ctx ?parent (box ~display:`contents []) in
      ignore (Lui_elements.mount ctx ~parent:anchor
        (view_with_virtualization ~page_title:None ~initial ~virtualize ~kind ~owner));
      anchor)

(* Toggle settings on the cached query instance. *)
let toggle_query_editor ~block_uuid =
  match Hashtbl.find_opt query_insts (Runtime.repo (), block_uuid, None) with
  | Some inst -> toggle_query_settings inst
  | None -> ()

(* re-run every mounted view — subscribed to the worker's
   "sync-db-changes" broadcast (Runtime.on_sync, run by worker_events) so
   result membership updates live; debounced so a burst of tx broadcasts
   coalesces into one refetch *)
let debounced_refresh = lazy (Ui_services.timers_debounce 150)

let pending_refresh_keys = ref []
let pending_refresh_unknown = ref false

let refresh_live_insts affected =
  if affected = [] then pending_refresh_unknown := true
  else pending_refresh_keys := List.rev_append affected !pending_refresh_keys;
  (Lazy.force debounced_refresh) (fun () ->
      let affected =
        if !pending_refresh_unknown then [] else !pending_refresh_keys
      in
      pending_refresh_keys := [];
      pending_refresh_unknown := false;
      Hashtbl.iter (fun _ inst ->
        if V.resource_watch_hit inst affected then
          let data_hit = V.data_watch_hit inst affected in
          match inst.V.kind with
          | V.KQuery _ ->
              (* Query settings live on the query block, which refresh already reads. *)
              refresh inst
          | _ ->
              load_views inst ~on_done:(fun () ->
                if Hashtbl.mem live inst.V.id then begin
                  let s = V.get inst in
                  match List.find_opt (fun v -> v.Wr.vu = s.V.view_uuid) s.V.views with
                  | Some v when s.V.view_ent = Some v ->
                      if data_hit then refresh inst
                  | Some v -> load_view_data inst ~configure:(fun s -> V.apply_view_entity s v)
                  | None -> ensure_default_view inst
                end)) live)

let () =
  install_ops ();
  Runtime.refresh_full_text_queries := (fun () ->
    incr view_data_revision;
    Hashtbl.iter (fun _ inst ->
      match inst.V.kind with
      | V.KQuery _ ->
          let _, source = query_source inst in
          (match Views_query.parse_src_result source with
           | Ok query when full_text_query query -> refresh inst
           | _ -> ())
      | _ -> ()) live);
  Outliner_ops.prime_queries_hook :=
    (fun ?visible_rows uuids ->
      match uuids, !Runtime.app_scheduler with
      | [], _ | _, None -> Js.Promise.resolve ()
      | _, Some sched ->
          let open Promise_ext in
          let* _ =
            Js.Promise.all
              (Array.of_list (List.map (fun u -> prime_query ?visible_rows ~sched u) uuids))
          in
          Js.Promise.resolve ());
  ignore (Runtime.on_sync (fun affected ->
    journal_refs := [];
    incr view_data_revision;
    refresh_live_insts affected))
