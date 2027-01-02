(* Inline markup parser: raw block-title text -> LUI elements.
   Mirrors the cljs renderer (components/block.cljs inline) — class names
   follow docs/e2e-contract.md exactly. *)

open Promise_ext
open Lui_elements
module D = Logseq_el
module U = I18n

(* Slice only the requested range. Melange String.sub first materializes
   the entire source, making repeated rich-text matches quadratic. Native
   Js.String.slice uses byte offsets; the web implementation uses UTF-16. *)
let sub s off len = Js.String.slice ~start:off ~end_:(off + len) s

(* positional substring index, -1 when absent — byte-compare, no
   allocation: Melange [String.sub] materializes the whole string per
   call, which made this scan O(n^2) on the web surface *)
let find_sub s i pat =
  let n = String.length s and m = String.length pat in
  if m = 0 then (if i >= 0 && i <= n then i else -1)
  else if i < 0 then -1
  else
    let c0 = String.unsafe_get pat 0 in
    let rec match_rest j k =
      k = m
      || (String.unsafe_get s (j + k) = String.unsafe_get pat k
          && match_rest j (k + 1))
    in
    let rec go j =
      if j + m > n then -1
      else if String.unsafe_get s j <> c0 then go (j + 1)
      else if match_rest j 1 then j
      else go (j + 1)
    in
    go i

(* A left-to-right parse can reuse both a found delimiter and a failed
   suffix search. Each parse owns its cache, including nested labels. *)
let substring_finder s =
  let searches = Hashtbl.create 4 in
  fun i pat ->
    match Hashtbl.find_opt searches pat with
    | Some (start, found) when i >= start && (found = -1 || i <= found) -> found
    | _ ->
        let found = find_sub s i pat in
        Hashtbl.replace searches pat (i, found);
        found

let show_brackets model =
  match Wire.get model.Model.graph_config "ui/show-brackets?" with
  | Some (Wire.Bool show) -> show
  | _ -> true

let show_brackets_cache = ref None

let show_brackets_signals model_source =
  match !show_brackets_cache with
  | Some (src, sigs) when src == model_source -> sigs
  | _ ->
      let show = Signal.cutoff Bool.equal (Signal.map show_brackets model_source) in
      let sigs =
        ( Signal.map (fun b -> if b then "[[" else "") show
        , Signal.map (fun b -> if b then "]]" else "") show )
      in
      show_brackets_cache := Some (model_source, sigs);
      sigs

(* Keep the bracket marker for web themes and for editable native blocks,
   where accessibility uses it to recognize a single link. Native table
   captions have no block editor and need only the text and its ink. *)
let reference_brackets context ~table model_source =
  let open_s, close_s = show_brackets_signals model_source in
  let style_class =
    if table && Lui_ui.host context = Lui_protocol.GenericHost then None
    else Some "bracket"
  in
  let data_attrs =
    if Platform.desktop then None
    else Some [ "style", "opacity:0.3;display:inline-flex" ]
  in
  let make value_signal =
    text ?style_class ~foreground:"muted-foreground" ?data_attrs ~value_signal []
  in
  make open_s, make close_s

let native_inline_parent context = function
  | Some parent ->
      Lui_ui.host context = Lui_protocol.GenericHost
      && (match Lui_runtime.extension_identifier context.Lui_ui.ui_application parent with
          | Some identifier -> identifier = "logseq-span"
          | None -> Lui_ui.node_kind context parent = Lui_protocol.Paragraph)
  | None -> false

let title_span ?key ?(attrs = []) ~style_class children =
  D.el ?key ~tag:"span" ~style_class ~attrs children


(* ---------- emitters ---------- *)

(* a.page-ref/a.tag carry imperative hooks — data-ref/data-uuid are
   read by document-delegated clicks (sidebar_state.on_doc_click),
   hover previews (popups_view a[data-ref]) and cljs-parity selectors
   (a.tag[data-ref][data-uuid][draggable] > span; link's
   .lui-link-content satisfies the child span) *)
(* installed by sidebar_state at startup — render_inline sits below it in
   the dependency graph, so the gesture dispatch arrives through this
   hook rather than a direct reference *)
let page_ref_gesture_press :
    (ctrl:bool -> shift:bool -> meta:bool -> string -> unit) ref =
  ref (fun ~ctrl:_ ~shift:_ ~meta:_ _ -> ())

let reference_hover =
  [ Ui_components.Prop.hover_background "var(--lx-accent-03, var(--ls-tertiary-background-color))"
  ; Ui_components.Prop.hover_foreground "var(--lx-accent-12, var(--ls-link-text-hover-color))" ]

(* mldoc/reference-label: a plain-text alias stays a bare string; a label
   whose inline parse matched non-plain constructs (math, emphasis, ...)
   keeps its parsed elements so they typeset inside the link. *)
type ref_label =
  | Ref_label_plain of string
  | Ref_label_rich of t

let reference_icon (icon : Node_icon.t) =
  Ui_components.with_props
    [ Ui_components.Prop.margin_left 1
    ; Ui_components.Prop.margin_right (if icon.icon_kind = "emoji" then 3 else 2) ]
    (Node_icon_view.el ~size:14. icon)

let page_link_inner ~(tag : bool) ?label ?uuid ?uuid_sig ?node_icon ?(preview = false) name : t =
 Lui_elements.scoped (fun context ->
  let name = String.trim name in
  (* SwiftUI Link activation also comes from keyboard/accessibility actions,
     where there is no document click to resolve a placeholder href. *)
  let url target = match Lui_ui.host context with
    | Lui_protocol.SwiftUIHost ->
        Runtime.nav_hash ("#/page/" ^ Ui_services.uri_encode_component target)
    | _ -> "#" in
  let native = Lui_ui.host context = Lui_protocol.GenericHost in
  let link_target = if native then None else Some `self_ in
  let plain value =
    match node_icon with
    | None -> Some value, []
    | Some icon -> None, [reference_icon icon; text ~value []]
  in
  let label_text, label_children =
    match label with
    | Some (Ref_label_plain l) when String.trim l <> "" -> plain l
    | Some (Ref_label_rich content) ->
        None, List.map reference_icon (Option.to_list node_icon) @ [content]
    | _ -> plain (if tag then "#" ^ name else name)
  in
  let cls =
    (if preview then "preview-ref-link " else "")
    ^ if tag then "tag" else "page-ref"
  in
  let fg =
    if tag then Ui_components.tag_link_foreground
    else "var(--lx-accent-11, var(--ls-link-text-color))"
  in
  let tag_style =
    if tag then
      [ ( "style"
        , "display:inline-flex;\
           align-items:center;cursor:pointer;border-radius:4px" )
      ]
    else []
  in
  let base =
    [ ("data-ref", String.lowercase_ascii name)
    ; ("tabindex", "0")
    ; ("draggable", "true") ]
  in
  (* .page-ref:hover accent — typed channel, no stylesheet hook *)
  let hover =
    if tag then fun element ->
      let element = Ui_components.tag_link_appearance ~in_block:true element in
      if Platform.desktop then element
      else Ui_components.with_props
        [ Ui_components.Prop.font_size "1rem"
        ; Ui_components.Prop.line_height "1.42857" ] element
    else
      Ui_components.with_props
        (reference_hover
         @ if native then [] else [ Ui_components.Prop.position `relative ])
  in
  (match uuid, uuid_sig with
  | Some u, _ ->
      hover
        (link ~cross:`center ~url:(url (if u = "" then name else u))
           ?target:link_target ~style_class:cls ?text:label_text
           ~foreground:fg
           ~data_attrs:(tag_style @ if u = "" then base else ("data-uuid", u) :: base)
           label_children)
  | None, None ->
      (* cljs anchors carry the label as a bare text child *)
      hover
        (link ~cross:`center ~url:(url name) ?target:link_target ~style_class:cls
           ~data_attrs:(base @ tag_style)
           ~foreground:fg ?text:label_text label_children)
  | None, Some u_sig ->
      (* cljs sets :data-uuid on the anchor once the page entity resolves;
         attrs apply is replace-semantic so emit the whole set *)
      hover
        (link ~cross:`center ~url:(reactive (fun uuid -> url (if uuid = "" then name else uuid)) u_sig)
           ?target:link_target ~style_class:cls ?text:label_text
           ~foreground:fg
           ~data_attrs:
          (reactive
             (fun u ->
               tag_style
               @ if u = "" then base else ("data-uuid", u) :: base)
             u_sig)
           label_children)))

let page_link ~tag ?label ?uuid_sig ?node_icon ?preview name : t =
  page_link_inner ~tag ?label ?uuid_sig ?node_icon ?preview name

(* ---- pull memoization ----
   Every [[name]]/uuid anchor used to fire its own thread-api/pull per
   mount. Memoize name->uuid and uuid->(title, is-page) per repo; the
   worker's sync-db-changes broadcast invalidates changed UUIDs and all
   missing names. A missing name has no UUID to match against a delta. *)

type ref_meta =
  { title : string
  ; is_page : bool
  ; is_math : bool
  ; node_icon : Node_icon.t option
  ; asset : Model.block option
  ; hl_page : int option (* Pdf-annotation → "P1" prefix on page-refs *)
  }

let ref_meta_fields =
  [ "block/uuid"; "block/title"; "block/name"
  ; "logseq.property.node/display-type"; "logseq.property/icon"
  ; "logseq.property.asset/type"; "logseq.property.asset/external-url"
  ; "logseq.property.asset/remote-metadata"
  ; "logseq.property.asset/width"; "logseq.property.asset/height"
  ; "logseq.property.asset/resize-metadata"; "logseq.property.asset/align"
  ; "logseq.property/ls-type"; "logseq.property.pdf/hl-page" ]

let ref_meta_properties = List.map (fun k -> Wire.Keyword k) ("block/tags" :: ref_meta_fields)

let ref_meta_pattern =
  Wire.String
    ("[" ^ String.concat " " (List.map (fun k -> ":" ^ k) ref_meta_fields)
     ^ " {:block/tags [:db/id :db/ident :logseq.property/icon]}]")

let plain_ref_meta title is_page is_math =
  { title; is_page; is_math; node_icon = None; asset = None; hl_page = None }

let ref_meta_of_wire w =
  Option.map
    (fun title ->
      { title
      ; node_icon = Node_icon.of_entity ~for_reference:true ~fallback:None w
      ; is_page =
          (match Wire.map_get_string w "block/name" with
           | Some n -> String.trim n <> ""
           | None -> false)
      ; is_math =
          Decode.prop_label w "logseq.property.node/display-type" = Some "math"
      ; asset =
          Option.map (fun _ -> Decode.block_of_wire w)
            (Wire.map_get_string w "logseq.property.asset/type")
      ; hl_page =
          (match Decode.prop_label w "logseq.property/ls-type" with
           | Some "annotation" -> (
               match Wire.get w "logseq.property.pdf/hl-page" with
               | Some (Wire.Int n) -> Some n
               | Some (Wire.Int64 n) -> Some (Int64.to_int n)
               | _ -> None)
           | _ -> None)
      })
    (Wire.map_get_string w "block/title")

let is_inline_media = function
  | "gif" | "svg" | "jpeg" | "ico" | "png" | "jpg" | "bmp" | "webp"
  | "avif" | "cr2" | "jxl" | "heic" | "heif"
  | "mp3" | "ogg" | "mpeg" | "wav" | "m4a" | "flac" | "wma" | "aac"
  | "mp4" | "webm" | "mov" | "flv" | "avi" | "mkv" -> true
  | _ -> false

type asset_reference = Preview | Inline_reference | Standalone_reference | Editor_reference

(* A formatting span or video segment can fill its own input without
   filling the containing block. Only the whole title gets a caption. *)
let nested_asset_context = function
  | Editor_reference -> Editor_reference
  | Preview -> Preview
  | Inline_reference | Standalone_reference -> Inline_reference

let image_reference kind ~title preview =
  match kind with
  | Standalone_reference ->
      column ~gap:4
        [ preview
        ; text ~value:title ~min_height:24 ~font_size:"0.75rem"
            ~foreground:"var(--ls-secondary-text-color)" [] ]
  | Inline_reference | Editor_reference | Preview -> preview

(* Installed by the platform asset view, which depends on the editor. *)
let inline_asset_renderer : (asset_reference -> string -> Model.block -> t) option ref = ref None

let render_asset kind uuid block =
  match !inline_asset_renderer with
  | Some render -> render kind uuid block
  | None -> invalid_arg "Inline asset renderer is not installed"

type pull_cache =
  { c_name_uuid : (string, string) Hashtbl.t
  ; c_uuid_meta : (string, ref_meta) Hashtbl.t
  ; image_sizes : (string, int * int) Hashtbl.t
  }

let pull_caches : (string, pull_cache) Hashtbl.t = Hashtbl.create 4

(* Temporal history metadata is authoritative only for the currently mounted
   Time Machine version. Keep it outside the live pull caches so preview or
   historical placeholder entries can never make live references stale. *)
let temporal_uuid_meta : (string, ref_meta) Hashtbl.t = Hashtbl.create 256
let temporal_name_uuid : (string, string) Hashtbl.t = Hashtbl.create 256
let temporal_owner_uuids : (string, unit) Hashtbl.t = Hashtbl.create 256

let clear_temporal_ref_metas () =
  Hashtbl.reset temporal_uuid_meta;
  Hashtbl.reset temporal_name_uuid;
  Hashtbl.reset temporal_owner_uuids

let prime_temporal_ref_meta uuid wire =
  (match Wire.get wire "block/name" with
   | Some (Wire.String name) when String.trim name <> "" ->
       Hashtbl.replace temporal_name_uuid (String.lowercase_ascii name) uuid
   | _ -> ());
  match ref_meta_of_wire wire with
  | Some meta -> Hashtbl.replace temporal_uuid_meta uuid meta
  | None -> ()

let prime_temporal_ref_placeholder uuid =
  if not (Hashtbl.mem temporal_uuid_meta uuid) then
    Hashtbl.replace temporal_uuid_meta uuid (plain_ref_meta uuid true false)

let prime_temporal_name_placeholder name =
  let key = String.lowercase_ascii name in
  if key <> "" && not (Hashtbl.mem temporal_name_uuid key) then
    Hashtbl.replace temporal_name_uuid key ""

let prime_temporal_owner uuid = Hashtbl.replace temporal_owner_uuids uuid ()

let temporal_owner owner =
  owner <> "" && Hashtbl.mem temporal_owner_uuids owner

let name_generation = ref 0

(* A name can be arbitrary inline text. Limit negative entries without
   evicting resolved anchors or overwriting a locally minted UUID. *)
let remember_missing cache generation key =
  if generation = !name_generation && String.length key <= 256
     && Hashtbl.length cache.c_name_uuid < 4096
     && not (Hashtbl.mem cache.c_name_uuid key)
  then Hashtbl.add cache.c_name_uuid key ""

let repo_cache repo =
  match Hashtbl.find_opt pull_caches repo with
  | Some c -> c
  | None ->
      let c =
        { c_name_uuid = Hashtbl.create 256
        ; c_uuid_meta = Hashtbl.create 256
        ; image_sizes = Hashtbl.create 32
        }
      in
      Hashtbl.replace pull_caches repo c;
      c

module Touched = Stdlib.Set.Make (String)
module Uuid_gens = Stdlib.Map.Make (String)

(* republish key for keyed rows: a keyed item keeps its mount whenever
   the spliced/refetched record is structurally equal, so rows whose
   rendered text depends on a touched entity would paint stale resolved
   refs forever. Pair [(reset_gen, uuid_gens)] into the row's reactive key:
   [reset_gen] bumps on invalidate-all (remounts every row — a rare
   unknown-delta path), and each invalidated uuid carries a fresh
   generation so re-invalidating a previously-touched entity still
   remounts the rows that mention it *)
let invalidation_gen = ref 0
let reset_gen = ref 0
let invalidated_gens = ref Uuid_gens.empty

let invalidation () = (!reset_gen, !invalidated_gens)

let title_uuid_gen_bumped title before after =
  let n = String.length title in
  let rec scan i start =
    if i + 1 >= n then false
    else if title.[i] = '[' && title.[i + 1] = '[' then scan (i + 1) (Some (i + 2))
    else if title.[i] = ']' && title.[i + 1] = ']' then
      match start with
      | Some first when i > first ->
          let key = sub title first (i - first) in
          (match Uuid_gens.find_opt key after with
           | Some _ as current when Uuid_gens.find_opt key before <> current -> true
           | _ -> scan (i + 1) None)
      | _ -> scan (i + 1) None
    else scan (i + 1) start
  in
  scan 0 None

let invalidate_pull_caches () =
  incr name_generation;
  Hashtbl.reset pull_caches;
  incr reset_gen;
  invalidated_gens := Uuid_gens.empty

(* drop only the entities a tx touched — a broadcast used to reset every
   repo cache, so each op re-pulled every [[ref]]/anchor title on the
   page (the N+1 pull storm in the profile) *)
let invalidate_pull_uuids (uuids : string list) =
  incr name_generation;
  invalidated_gens :=
    List.fold_left
      (fun m u ->
        incr invalidation_gen;
        Uuid_gens.add u !invalidation_gen m)
      !invalidated_gens uuids;
  let touched = Touched.of_list uuids in
  Hashtbl.iter
    (fun _repo c ->
      List.iter (fun uuid ->
        Hashtbl.remove c.c_uuid_meta uuid;
        Hashtbl.remove c.image_sizes uuid) uuids;
      Hashtbl.filter_map_inplace
        (fun _ u -> if u = "" || Touched.mem u touched then None else Some u)
        c.c_name_uuid)
    pull_caches

(* uuids minted by a local title save (the [[name]] -> [[uuid]] rewrite):
   the save's own broadcast invalidates c_uuid_meta before the anchor's
   pull resolves, so the just-committed title is kept here — the pull
   still runs and replaces it with the committed form *)
let minted_meta : (string, ref_meta) Hashtbl.t = Hashtbl.create 32

let prime_ref_metas (metas : (string * string) list) =
  List.iter
    (fun (name, u) ->
      Hashtbl.replace minted_meta u (plain_ref_meta name true false))
    metas;
  match (Runtime.model ()).Model.repo with
  | None -> ()
  | Some repo ->
      let cache = repo_cache repo in
      List.iter
        (fun (name, u) ->
          Hashtbl.replace cache.c_uuid_meta u (plain_ref_meta name true false);
          Hashtbl.replace cache.c_name_uuid
            (String.lowercase_ascii name) u)
        metas

(* same priming for an entity already pulled elsewhere (a resolved
   [[name]] -> uuid lookup) — caches only, no minted entry *)
let prime_pull_meta ~name ~uuid ~entity =
  match (Runtime.model ()).Model.repo with
  | None -> ()
  | Some repo ->
      let cache = repo_cache repo in
      Hashtbl.replace cache.c_name_uuid (String.lowercase_ascii name) uuid;
      Option.iter (Hashtbl.replace cache.c_uuid_meta uuid)
        (ref_meta_of_wire entity)

(* batch-fill both caches from a get-blocks response — a page's [[ref]]
   anchors then mount on hits instead of paying a thread-api/pull each *)
let prime_pull_caches ~generation repo (w : Wire.t) =
  let cache = repo_cache repo in
  List.iter
    (fun pair ->
      let uuid =
        match Wire.block_of_pair pair with
        | Some blk -> (
            match Wire.map_get_uuid blk "block/uuid" with
            | Some uuid ->
                Option.iter (Hashtbl.replace cache.c_uuid_meta uuid)
                  (ref_meta_of_wire blk);
                Some uuid
            | None -> None)
        | None -> None
      in
      (* name-ref requests echo a plain-string id — seed name->uuid off
         it; a miss records "" so unresolvable [[names]] stop re-pulling
         on every mount *)
      (match Wire.get pair "id" with
       | Some (Wire.String s) when not (Wire.is_uuid_string s) ->
           let key = String.lowercase_ascii s in
           (match uuid with
            | Some u -> Hashtbl.replace cache.c_name_uuid key u
            | None -> remember_missing cache generation key)
       | _ -> ()))
    (Wire.elems w)

(* Editing uses the same metadata cache as rendered references. *)
let ref_meta_for_edit repo uuid =
  let cache = repo_cache repo in
  let for_edit meta = (meta.title, meta.is_page, meta.is_math) in
  match Hashtbl.find_opt cache.c_uuid_meta uuid with
  | Some meta -> Js.Promise.resolve (Some (for_edit meta))
  | None ->
      let* w =
        Runtime.invoke3 "thread-api/pull" (Wire.String repo)
          ref_meta_pattern
          (Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid uuid ])
      in
      let meta = ref_meta_of_wire w in
      Option.iter (Hashtbl.replace cache.c_uuid_meta uuid) meta;
      Js.Promise.resolve (Option.map for_edit meta)

let first_line title =
  match String.index_opt title '\n' with
  | Some i -> String.sub title 0 i
  | None -> title

(* Coalesce reference-metadata misses from the same mount/scroll batch into a
   single thread-api/pull-many (keeping thread-api/pull for single misses) and
   publish all resolved signals together so scrolling does not trigger N+1 RPCs
   or per-row layout storms. *)
type pending_ref_pull = {
  by_key : (string, Wire.t * (Wire.t option -> unit) list ref) Hashtbl.t;
  mutable scheduled : bool;
}

let pending_ref_pulls : (string, pending_ref_pull) Hashtbl.t = Hashtbl.create 4

let queue_ref_meta_pull ?(on_error = fun () -> ()) ~repo ~key ~ref_wire on_result =
  let on_result = function Some w -> on_result w | None -> on_error () in
  let batch =
    match Hashtbl.find_opt pending_ref_pulls repo with
    | Some b -> b
    | None ->
        let b = { by_key = Hashtbl.create 16; scheduled = false } in
        Hashtbl.replace pending_ref_pulls repo b;
        b
  in
  (match Hashtbl.find_opt batch.by_key key with
   | Some (_, waiters) -> waiters := on_result :: !waiters
   | None ->
       let waiters = ref [ on_result ] in
       Hashtbl.replace batch.by_key key (ref_wire, waiters));
  if not batch.scheduled then begin
    batch.scheduled <- true;
    !Runtime.schedule_flush (fun () ->
      batch.scheduled <- false;
      let items =
        Hashtbl.fold
          (fun _ (rw, waiters) acc -> (rw, List.rev !waiters) :: acc)
          batch.by_key []
      in
      Hashtbl.clear batch.by_key;
      let request, results =
        match items with
        | [rw, _] ->
            Runtime.invoke3 "thread-api/pull" (Wire.String repo) ref_meta_pattern rw,
            (fun w -> [w])
        | _ ->
            Runtime.invoke3 "thread-api/pull-many" (Wire.String repo)
              ref_meta_pattern (Wire.Array (List.map fst items)), Wire.elems
      in
      let rec deliver items rows =
        match items, rows with
        | [], _ -> ()
        | (_, waiters) :: rest, [] ->
            List.iter (fun cb -> cb None) waiters;
            deliver rest []
        | (_, waiters) :: rest, r :: rs ->
            List.iter (fun cb -> cb (Some r)) waiters;
            deliver rest rs
      in
      (* A publication error must never replay already delivered callbacks. *)
      let received = ref false in
      let published =
        let* w = request in
        received := true;
        Runtime.publish_together (fun () -> deliver items (results w));
        Js.Promise.resolve () in
      ignore (published |> Js.Promise.catch (fun error ->
          if !received then published
          else begin
            Ui_services.log_error ("Reference metadata lookup failed", error);
            deliver items [];
            Js.Promise.resolve ()
          end)))
  end

let queue_workspace_title repo uuid done_ =
  let cache = repo_cache repo in
  queue_ref_meta_pull ~repo ~key:("u:" ^ uuid)
    ~ref_wire:(Wire.Array [Wire.Keyword "block/uuid"; Wire.Uuid uuid])
    ~on_error:(fun () -> done_ false)
    (fun w ->
      let meta = ref_meta_of_wire w in
      Option.iter (Hashtbl.replace cache.c_uuid_meta uuid) meta;
      done_ (Option.is_some meta))

(* resolved-meta signal behind [c_uuid_meta]: initialized synchronously
   on a cache hit (plain set — the mount's own flush publishes it), the
   pull fills + publishes on a miss *)
let uuid_meta_state context uuid ~fallback ?(miss = None) ?(owner = "") () =
  let st = Signal.state context.Lui_ui.ui_scheduler fallback in
  let sync = ref true in
  Render_state.with_repo (fun repo ->
      let cache = repo_cache repo in
      match (if temporal_owner owner then Hashtbl.find_opt temporal_uuid_meta uuid else None) with
      | Some meta ->
          if !sync then Signal.set st meta
          else Runtime.signal_set st meta
      | None ->
      match Hashtbl.find_opt cache.c_uuid_meta uuid with
      | Some meta ->
          if !sync then Signal.set st meta
          else Runtime.signal_set st meta
      | None ->
          let minted = Hashtbl.find_opt minted_meta uuid in
          (match minted with
           | Some m ->
               if !sync then Signal.set st m
               else Runtime.signal_set st m
           | None -> ());
          queue_ref_meta_pull ~repo ~key:("u:" ^ uuid)
            ~ref_wire:(Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid uuid ])
            (fun w ->
              match ref_meta_of_wire w with
              | Some meta when String.trim meta.title <> ""
                               || (Ui_services.env_native_block_controls () && Option.is_some meta.asset) ->
                  Hashtbl.replace cache.c_uuid_meta uuid meta;
                  Hashtbl.remove minted_meta uuid;
                  Runtime.signal_set st meta
              | _ -> (
                  (* keep the minted title when the pull can't confirm —
                     a deleted entity falls back to the caller's miss *)
                  match miss, minted with
                  | Some m, None -> Runtime.signal_set st m
                  | _ -> ())));
  sync := false;
  st

(* name-based ref -> resolved entity uuid via thread-api/pull (empty string
   until the pull returns; cljs resolves through a react subscription) *)
let name_uuid_state context ?(owner = "") name =
  let initial = ref "" and state = ref None in
  let resolve u =
    match !state with Some st -> Runtime.signal_set st u | None -> initial := u
  in
  Render_state.with_repo (fun repo ->
      let cache = repo_cache repo in
      let key = String.lowercase_ascii name in
      match (if temporal_owner owner then Hashtbl.find_opt temporal_name_uuid key else None) with
      | Some u -> resolve u
      | None ->
      match Hashtbl.find_opt cache.c_name_uuid key with
      | Some u -> resolve u
      | None ->
          (* The route page is already in hand. [[Hub]] on a Hub
             backlink must not each pay a thread-api/pull before the
             first row layout. *)
          let seeded = ref false in
          (match (Runtime.model ()).Model.route_page with
           | Some p
             when String.lowercase_ascii p.Model.page_title = key -> (
               match p.Model.page_uuid with
               | Some u ->
                   seeded := true;
                   Hashtbl.replace cache.c_name_uuid key u;
                   Hashtbl.replace cache.c_uuid_meta u
                     { (plain_ref_meta p.Model.page_title true false) with
                       node_icon = (if p.page_is_tag || p.page_is_property then p.page_icon
                                    else Model.page_node_icon p) };
                   resolve u
               | None -> ())
           | _ -> ());
          if not !seeded then
            let generation = !name_generation in
            queue_ref_meta_pull ~repo ~key:("n:" ^ key)
              ~ref_wire:(Wire.Array [ Wire.Keyword "block/name"; Wire.String key ])
              (fun w ->
                match Wire.map_get_uuid w "block/uuid" with
                | Some u ->
                    Hashtbl.replace cache.c_name_uuid key u;
                    Option.iter (Hashtbl.replace cache.c_uuid_meta u) (ref_meta_of_wire w);
                    resolve u
                | None -> if w = Wire.Nil then remember_missing cache generation key));
  let st = Signal.state context.Lui_ui.ui_scheduler !initial in
  state := Some st;
  st

let link_hover_serial = ref 0

let external_link ?(label = "") href label_els =
  let local = Platform.is_file_url href in
  let portable_hover = String.starts_with ~prefix:"http" href in
  let make_anchor ?scope ?identifier frame_ref =
    let emit_json phase (x, y, width, height) =
      !Plugin_renderer_hooks.fire_link_hover_hook
        (Json.Object
           [ ("phase", Json.String phase)
           ; ("url", Json.String href)
           ; ("text", Json.String label)
           ; ("rect", Json.Object
               [ ("x", Json.Number x); ("y", Json.Number y)
               ; ("width", Json.Number width); ("height", Json.Number height) ]) ])
    in
    let hover_ticket = ref 0 in
    let measured_rect = ref None in
    let emit phase =
      incr hover_ticket;
      let ticket = !hover_ticket in
      match scope, identifier with
      | Some scope, Some identifier when phase = "enter" ->
          (* LUI frame events are parent-relative layout geometry. Popup
             anchors are viewport rectangles, so measure the retained anchor
             through the host's painted-node path instead of adding parent
             offsets here. *)
          Ui_effect.task ~scope (Ui_services.dom_measure_rect identifier)
            ~ok:(fun rect ->
              if !hover_ticket = ticket then begin
                measured_rect := Some rect;
                emit_json phase rect
              end)
            ~error:(fun _ -> ())
      | _ ->
          let rect = match !measured_rect, !frame_ref with
            | Some rect, _ -> rect
            | None, Some frame -> frame.Lui_elements.x, frame.y, frame.width, frame.height
            | None, None -> 0., 0., 0., 0. in
          emit_json phase rect
    in
    link ~url:href ~target:`blank
      ?foreground:(if local then None else
        Some "var(--lx-accent-11, var(--ls-link-text-color))")
      ?icon:(if local then Some (`app "file") else None)
      ?on_press:(if local && Daemon_client.is_electron ()
        then Some (fun _ -> Ui_services.env_open_url href) else None)
      ?accessibility_identifier:identifier
      ?on_frame:(if portable_hover then Some (fun frame -> frame_ref := Some frame) else None)
      ?on_pointer_enter:(if portable_hover then Some (fun _ -> emit "enter") else None)
      ?on_pointer_leave:(if portable_hover then Some (fun _ -> emit "leave") else None)
      ~style_class:(if local then "asset-ref" else "external-link")
      label_els
  in
  (* Upstream .external-link carries a permanent underline affordance
     (cljs uses border-bottom; the typed channel has no per-side border,
     so text-decoration underline is the portable equivalent) plus a
     hover accent shift — both are the link affordance upstream users
     read as clickable. *)
  Ui_components.with_props
    [ Ui_components.Prop.text_decoration "underline"
    ; Ui_components.Prop.hover_foreground
        "var(--lx-accent-11, var(--ls-link-text-hover-color))" ]
    (if portable_hover then
       Lui_elements.scoped (fun ctx ->
         incr link_hover_serial;
         let identifier = "link-hover-" ^ string_of_int !link_hover_serial in
         make_anchor ~scope:ctx.Lui_ui.ui_scope ~identifier (ref None))
     else make_anchor (ref None))

(* Keep the same outer box before and after decoding. Metadata-free
   images fit inside the reservation without forcing a new aspect ratio. *)
let image_box width height =
  match width, height with
  | Some w, Some h -> w, h
  | Some w, None -> w, max 1 (w * 3 / 4)
  | None, Some h -> max 1 (h * 4 / 3), h
  | None, None -> 250, 187

let image_backdrop = "hsl(var(--secondary))"

let image_ratio (w, h) = ["style", Printf.sprintf "--image-ratio:%d / %d" w h]

(* Keep natural dimensions across virtual row remounts, but not large data URLs. *)
let remember_image cache src size =
  if String.length src <= 4096 then begin
    if Hashtbl.length cache.image_sizes >= 2048 && not (Hashtbl.mem cache.image_sizes src)
    then Hashtbl.clear cache.image_sizes;
    Hashtbl.replace cache.image_sizes src size
  end

let remember_asset (b : Model.block) =
  match b.block_asset_width, b.block_asset_height with
  | Some w, Some h when w > 0 && h > 0 ->
      let cache = repo_cache (Runtime.repo ()) in
      Option.iter (fun url -> remember_image cache url (w,h)) b.block_asset_url;
      Option.iter (fun uuid -> remember_image cache uuid (w,h)) b.block_uuid
  | _ -> ()

let known_size cache src =
  match Hashtbl.find_opt cache.image_sizes src with
  | Some _ as size -> size
  | None when Str_util.starts_with src "assets/" || Str_util.starts_with src "../assets/"
              || Str_util.starts_with src "./assets/" ->
      let uuid = Filename.remove_extension (Filename.basename src) in
      if not (Wire.is_uuid_string uuid) then None else
      (match Hashtbl.find_opt cache.c_uuid_meta uuid with
      | Some {asset=Some {block_asset_width=Some w; block_asset_height=Some h; _}; _}
          when w > 0 && h > 0 -> Some (w,h)
      | _ -> Hashtbl.find_opt cache.image_sizes uuid)
  | None -> None

let markdown_box width height natural =
  match width, height, natural with
  | None, None, Some (w,h) when Platform.desktop && w > 250 ->
      250, max 1 (250 * h / w)
  | None, None, Some size -> size
  | Some w, None, Some (nw,nh) -> w, max 1 (w * nh / nw)
  | None, Some h, Some (nw,nh) -> max 1 (h * nw / nh), h
  | _ -> image_box width height

(* Both web load events and native natural-size events can arrive after disposal. *)
let pending_images = Hashtbl.create 16
let image_loaded node ~url ~width ~height =
  match Hashtbl.find_opt pending_images node with
  | Some (expected, publish) when expected = url && width > 0 && height > 0 ->
      Hashtbl.remove pending_images node;
      publish (width,height)
  | _ -> ()

let read_image_size : (int -> (int * int) option) ref = ref (fun _ -> None)

let image_el ~src ~alt ~width ~height =
  let url = Platform.media_url src in
  let frame = custom (fun context parent ->
    let cache = repo_cache (Runtime.repo ()) in
    let known = known_size cache src in
    let initial = markdown_box width height known in
    let size = Signal.state context.Lui_ui.ui_scheduler initial in
    let dimensions = Signal.value size in
    let id = ref 0 in
    let on_load () =
      Option.iter (fun (width,height) -> image_loaded !id ~url ~width ~height)
        (!read_image_size !id) in
    let node = mount context ?parent
      (Ui_parts.int_prop Lui_protocol.WidthValue ~value:(reactive fst dimensions)
       (Ui_parts.int_prop Lui_protocol.HeightValue ~value:(reactive snd dimensions)
       (Ui_components.with_props [Ui_components.Prop.image_fit `fit] @@
       image ~url ~alt ~on_load ~data_attrs:(reactive image_ratio dimensions)
         ~corner_radius:4 ~background:image_backdrop
         ~loading:`lazy_ ~referrer_policy:`no_referrer []))) in
    id := node;
    if not Platform.desktop then
      Lui_ui.accessibility_identifier context node ("markdown-img-" ^ string_of_int node);
    Hashtbl.replace pending_images node (url, fun natural ->
      remember_image cache src natural;
      let measured = markdown_box width height (Some natural) in
      (* Native rows keep their first reservation until the next mount. *)
      if initial <> measured && not (Platform.desktop && known = None)
      then Runtime.signal_set size measured);
    Signal.on_dispose context.ui_scope (fun () -> Hashtbl.remove pending_images node);
    node) in
  box ~style_class:"asset-container image normalize" [frame]

(* cljs asset-link pdf branch: a ![alt](x.pdf) embed renders
   a.asset-ref.is-pdf whose click opens the in-app pdf viewer — an
   <img> cannot show a pdf. The opener is registered by the pdf
   extension at boot (Pdf.install): render_inline sits below the
   extension layer in the dep graph *)
let pdf_link_press : (src:string -> unit) ref = ref (fun ~src:_ -> ())
let pdf_link_new_window_press : (src:string -> unit) option ref = ref None

(* Zotero file macros use the same inversion: the concrete asset opener
   belongs to the pdf extension layer and is installed at boot. *)
let zotero_pdf_press : (path:string -> unit) ref = ref (fun ~path:_ -> ())

let pdf_link_el ~src ~alt : t =
  (* modifiers travel on PressDetail before the plain press, matching the
     property-chip gesture path *)
  let mods = ref 0 in
  let note_press (d : pointer_detail) = mods := d.Lui_protocol.modifiers in
  let activate _ =
    let m = !mods in
    mods := 0;
    let primary =
      if Ui_services.env_is_mac () then m land 4 <> 0 else m land 1 <> 0
    in
    match !pdf_link_new_window_press with
    | Some open_new when primary && m land 2 <> 0 -> open_new ~src
    | _ -> !pdf_link_press ~src
  in
  Ui_components.with_props [Ui_components.Prop.cursor `pointer] @@
  Ui_parts.pressable ~on_press:activate
    (text ~style_class:"is-pdf" ~value:alt ~on_pointer_down:note_press [])

(* inline <code>/<b>/<i>/<em>/<mark>/<del>/<u>/<s>/<sub>/<sup>/
   <strong>/<kbd> styling comes from element-selector CSS
   (:not(pre) > code, mark {…}) — ~as_ retags the text kind *)
(* inline `code` — mirrors the ed-code typed props (frag_binds): mono
   family, 0.9em, inline-code bg/fg, 1.45 line-height, 3x5 padding *)
let read_source_start_attr = "data-read-source-start"
let read_source_atomic_end_attr = "data-read-source-atomic-end"
let formatted_line_attr = "data-native-formatted-line"
let read_source_row_end_attr = "data-read-source-row-end"
let read_source_deltas_attr = "data-read-source-deltas"

let read_source_attrs start = [ read_source_start_attr, string_of_int start ]

let read_source_atomic_attrs start stop =
  (read_source_atomic_end_attr, string_of_int stop) :: read_source_attrs start

let code_span ?source_start s =
  text ~as_:`Code ~value:s
    ?data_attrs:(Option.map read_source_attrs source_start)
    ~font_family:"MonoLisa, 'Fira Code', Monaco, Menlo, Consolas, \
                 'COURIER NEW', monospace"
    ~font_size:"0.9em"
    ~background:"var(--lx-gray-06, var(--ls-page-inline-code-bg-color))"
    ~foreground:"var(--lx-gray-11, var(--ls-page-inline-code-color))"
    ~line_height:"1.45" ~padding_vertical:3 ~padding_horizontal:5 []

(* cljs extensions/latex: the logseq-katex extension slot carries the
   .latex/.latex-inline classes, a generated #ls-katex-* id, and a
   .opacity-0 child holding the raw tex; the Render_libs doc-scan
   lazy-loads katex.min.js + mhchem.min.js and calls katex.render into
   the slot. *)
let katex_el ?display_row ?source_formula ~block ~display tex : t =
  Logseq_katex.el ?display_row ?source_formula ~block ~display ~tex ()

(* cljs extensions/video/youtube parse-timestamp:
   ^(?:(\d+):)?([0-5]?\d):([0-5]?\d)$ or ^\d+$ (plain seconds) *)
let parse_timestamp s : int option =
  let digits s =
    s <> "" && String.for_all (fun c -> c >= '0' && c <= '9') s
  in
  let m_or_s v = String.length v <= 2 && digits v && int_of_string v <= 59 in
  if digits s then int_of_string_opt s
  else
    match String.split_on_char ':' s with
    | [ m; sec ] when m_or_s m && m_or_s sec ->
        Some ((int_of_string m * 60) + int_of_string sec)
    | [ h; m; sec ] when digits h && m_or_s m && m_or_s sec ->
        let remainder = (int_of_string m * 60) + int_of_string sec in
        (match int_of_string_opt h with
         | Some hours when hours <= (max_int - remainder) / 3600 ->
             Some ((hours * 3600) + remainder)
         | _ -> None)
    | _ -> None

(* cljs seconds->display: pad [h;m;s] to 2 digits, drop hours iff "00" *)
let seconds_display seconds =
  let pad v = if v < 10 then "0" ^ string_of_int v else string_of_int v in
  let h = pad (seconds / 3600)
  and m = pad (seconds / 60 mod 60)
  and s = pad (seconds mod 60) in
  if h = "00" then m ^ ":" ^ s else h ^ ":" ^ m ^ ":" ^ s

(* cljs youtube/timestamp: a.youtube-timestamp with the clock icon +
   seconds->display label; the click handler lives in Render_libs
   (delegated el_closest a.youtube-timestamp) *)
let timestamp_el seconds : t =
 Lui_elements.scoped (fun _ ->
  Render_libs.ensure ();
  (Ui_components.with_props
    [ ( Ui_components.Prop.hover_foreground
          "var(--lx-accent-12, var(--ls-link-text-hover-color))" ) ]
    (link ~url:"#" ~target:`self_ ~style_class:"youtube-timestamp"
       ~foreground:"var(--lx-accent-11, var(--ls-link-text-color))"
       ~data_attrs:
      [ ( "style"
        , "display:inline-flex;align-items:center;gap:0.25em;\
           width:fit-content;white-space:nowrap;line-height:1" )
      ]
    [ icon ~key:"yti" ~style_class:"youtube-timestamp-icon"
        ~name:(`app "youtube-timestamp-icon") ~point_size:20 []
    ; text ~key:"ytl" ~style_class:"youtube-timestamp-label"
        ~value:(seconds_display seconds)
        [] ])))

(* emphasis is a logseq-<tag> host, not text ~as_: its children are the
   parsed run and may carry logseq-* nodes (emoji/katex/link labels),
   which a standard text node rejects on native (and whose children some
   backends never draw). try_html_tag pre-maps ins->u, s->del.

   The tag only styles on the DOM backend (UA rules). Emit the same
   styling through the attrs `style` channel — the native declaration
   decoder maps font-weight/font-style/text-decoration/background/
   color/padding/border-radius to native equivalents, so emphasis reads
   identically on native. *)
let emph tag children =
  let style =
    match tag with
    | "b" | "strong" -> "font-weight:bolder"
    | "i" | "em" -> "font-style:italic"
    | "del" | "s" -> "text-decoration:line-through"
    | "u" | "ins" -> "text-decoration:underline"
    | "mark" ->
        "background-color:var(--ls-page-mark-bg-color,#fef3ac);\
         color:var(--ls-page-mark-color,#262626);padding:0 4px;\
         border-radius:4px"
    | _ -> ""
  in
  D.el ~tag ~attrs:(if style = "" then [] else [ ("style", style) ])
    children

(* ---------- <day> dates ---------- *)

let day_diff ~y ~m ~d =
  let open Js.Date in
  let utc_of y m d = utc ~year:y ~month:(m -. 1.0) ~date:d () in
  let now = fromFloat (now ()) in
  let t0 =
    utc_of (getFullYear now) (getMonth now +. 1.0) (getDate now)
  in
  let t1 = utc_of (float y) (float m) (float d) in
  (* Both dates are UTC midnights. Their difference is an integral day count. *)
  int_of_float ((t1 -. t0) /. 86400000.)

let date_label ?title y m d =
  match day_diff ~y ~m ~d with
  | 0 -> I18n.t "date.nlp/today"
  | -1 -> I18n.t "date.nlp/yesterday"
  | 1 -> I18n.t "date.nlp/tomorrow"
  | _ -> (match title with Some s -> s | None -> Dates.journal_title_ymd ~y ~m ~d)

(* cljs components/block.cljs timestamp: span.timestamp keeps the
   literal <YYYY-MM-DD ...> text inline (active attr marks <..> vs [..]) *)
let timestamp_text_el ?source_start literal =
  (* cljs span.timestamp[active] — the active attr has no readers *)
  text ~style_class:"timestamp" ~margin_horizontal:4
    ?data_attrs:(Option.map read_source_attrs source_start) ~value:literal []

(* ---------- cloze ---------- *)

(* Cards review pre-reveals clozes (cljs {:show-cloze? true} on
   blocks-container). Consulted only at cloze mount time — Cards_state
   raises it while a revealed card subtree mounts; page subtrees that
   mount with it set get the same treatment, matching cljs where the
   flag is a shared render option. *)
let cloze_reveal_all = ref false

(* cljs fsrs.cljs cloze-cp: every \\ segment before the last belongs to
   the answer; only the final segment is the cue. *)
let cloze_answer_cue arg_str =
  let rec last_from pos acc =
    match find_sub arg_str pos "\\\\" with
    | j when j >= 0 -> last_from (j + 2) j
    | _ -> acc
  in
  match last_from 0 (-1) with
  | j when j >= 0 ->
      let cue = String.trim (sub arg_str (j + 2) (String.length arg_str - j - 2)) in
      (String.trim (sub arg_str 0 j), if cue = "" then None else Some cue)
  | _ -> (String.trim arg_str, None)

(* {{cloze answer\\cue}} — activation toggles the cue and the inline answer. *)
let cloze_el answer cue : t =
 Lui_elements.custom (fun context parent ->
  let open_ = Signal.state context.Lui_ui.ui_scheduler !cloze_reveal_all in
  let revealed = Signal.value open_ in
  let native = Lui_ui.host context = Lui_protocol.GenericHost in
  let activate () = Runtime.signal_set open_ (not (Runtime.signal_get open_)) in
  let hidden_text = match cue with Some c -> "(" ^ c ^ ")" | None -> "[...]" in
  let node =
    Lui_elements.mount context ?parent (Ui_parts.class_signal revealed
      (fun is_open -> if is_open then "cloze cloze-revealed" else "cloze")
      (text
         ?on_press:(if native then Some activate else None)
         ~data_attrs:
           (reactive
              (fun is_open ->
                [ ("role", "button"); ("tabindex", "0")
                ; ("aria-pressed", string_of_bool is_open) ])
              revealed)
         [ reactive
             (fun is_open ->
               if is_open then text (D.txt "[" :: answer @ [ D.txt "]" ])
               else D.txt hidden_text)
             revealed ]))
  in
  let id = "cloze-" ^ string_of_int node in
  Lui_ui.string_property context node Lui_protocol.AccessibilityIdentifier id;
  (* Web capture keeps delegated activation separate from inner controls. *)
  if not native then
    Ui_services.dom_subscribe_activation ~scope:context.Lui_ui.ui_scope
      ~accepts:(fun target ->
        match target.Ui_services.closest ".cloze" with
        | Some cloze when cloze.id () = id ->
            not
              (Option.fold ~none:false ~some:cloze.contains
                 (target.closest "a, button, .is-pdf"))
        | _ -> false)
      activate;
  node)

(* ---------- macros ---------- *)

let macro_args body =
  match String.index_opt body ' ' with
  | None -> (String.trim body, "")
  | Some i ->
      (String.lowercase_ascii (sub body 0 i)
      , String.trim (sub body (i + 1) (String.length body - i - 1)))

let function_macro_end s start fallback =
  let length = String.length s in
  let rec scan i braces quoted =
    if i >= length then fallback
    else match s.[i] with
      | '\\' -> scan (i + 2) braces quoted
      | '"' -> scan (i + 1) braces (not quoted)
      | '{' when not quoted -> scan (i + 1) (braces + 1) false
      | '}' when not quoted && braces > 0 -> scan (i + 1) (braces - 1) false
      | '}' when not quoted && Str_util.starts_at s i "}}" -> i
      | _ -> scan (i + 1) braces quoted
  in
  scan start 0 false

(* mldoc inline.ml macro_arg: a [[page ref]], [nested](link),
   or "quoted" arg may contain commas — only the bare
   fallback splits at ',' *)
let split_macro_args args =
  let n = String.length args in
  let buf = Buffer.create n in
  let out = ref [] in
  let push () =
    let a = String.trim (Buffer.contents buf) in
    Buffer.clear buf;
    if a <> "" then out := a :: !out
  in
  let rec go i depth quoted =
    if i >= n then (
      push ();
      List.rev !out)
    else
      let c = String.unsafe_get args i in
      if quoted then (
        Buffer.add_char buf c;
        match c with
        | '\\' when i + 1 < n ->
            Buffer.add_char buf (String.unsafe_get args (i + 1));
            go (i + 2) depth quoted
        | '"' -> go (i + 1) depth false
        | _ -> go (i + 1) depth quoted)
      else
        match c with
        | '"' ->
            Buffer.add_char buf c;
            go (i + 1) depth true
        | '[' ->
            Buffer.add_char buf c;
            go (i + 1) (depth + 1) quoted
        | ']' ->
            Buffer.add_char buf c;
            let depth' = max 0 (depth - 1) in
            if depth' = 0 && i + 1 < n && args.[i + 1] = '(' then
              (* (url) tail of a nested link — commas inside are part
                 of the same argument *)
              go_link_tail (i + 1) 1
            else go (i + 1) depth' quoted
        | ',' when depth = 0 ->
            push ();
            go (i + 1) depth quoted
        | _ ->
            Buffer.add_char buf c;
            go (i + 1) depth quoted
  and go_link_tail i pd =
    if i >= n then (
      push ();
      List.rev !out)
    else
      match String.unsafe_get args i with
      | '(' ->
          Buffer.add_char buf '(';
          go_link_tail (i + 1) (pd + 1)
      | ')' ->
          Buffer.add_char buf ')';
          if pd = 1 then go (i + 1) 0 false else go_link_tail (i + 1) (pd - 1)
      | c ->
          Buffer.add_char buf c;
          go_link_tail (i + 1) pd
  in
  go 0 0 false

(* cljs macro-cp: when the args are ≥2 and the first opens a page ref
   while the last closes one, the whole list is a single (multi-ref)
   argument *)
let macro_arguments arg_str =
  match split_macro_args arg_str with
  | (first :: _) as args
    when List.length args >= 2
         && Str_util.starts_with first "[["
         && Str_util.ends_with (List.nth args (List.length args - 1)) "]]" ->
      [ String.concat ", " args ]
  | args -> args

(* cljs macro->text *)
let macro_to_text name arguments =
  match arguments with
  | [] | [ "null" ] -> "{{" ^ name ^ "}}"
  | _ -> "{{" ^ name ^ " " ^ String.concat ", " arguments ^ "}}"

(* ---------- video embeds (cljs extensions/video.cljs) ---------- *)

let is_digit c = c >= '0' && c <= '9'

(* [\w-]+ at position j *)
let word_id_at s j =
  let n = String.length s in
  let rec stop i =
    if i < n then
      match String.unsafe_get s i with
      | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_' | '-' -> stop (i + 1)
      | _ -> i
    else i
  in
  match stop j - j with
  | len when len > 0 -> Some (sub s j len)
  | _ -> None

let is_word_id s =
  s <> "" && String.for_all (fun c ->
    (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
    || (c >= '0' && c <= '9') || c = '_' || c = '-') s

(* cljs common-util/url? — a scheme:// URL *)
let looks_like_url s =
  let n = String.length s in
  if n < 4 then false
  else
    match s.[0] with
    | 'a' .. 'z' | 'A' .. 'Z' ->
        let rec go i =
          i < n
          &&
          match String.unsafe_get s i with
          | ':' -> i + 2 < n && s.[i + 1] = '/' && s.[i + 2] = '/'
          | 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '+' | '-' | '.' ->
              go (i + 1)
          | _ -> false
        in
        go 1
    | _ -> false

(* -> (lowercased host, path incl. leading '/' or "") — the cljs video
   regexes allow //, http(s):// or bare host prefixes *)
let host_path_of_url url =
  let s = String.trim url in
  let s =
    if Str_util.starts_with_ci s "https://" then
      sub s 8 (String.length s - 8)
    else if Str_util.starts_with_ci s "http://" then
      sub s 7 (String.length s - 7)
    else if Str_util.starts_with s "//" then
      sub s 2 (String.length s - 2)
    else s
  in
  match String.index_opt s '/' with
  | Some i ->
      (String.lowercase_ascii (sub s 0 i)
      , sub s i (String.length s - i))
  | None -> (String.lowercase_ascii s, "")

(* cljs video regexes gate the host on (www|m)?\. style groups — a
   subdomain outside the listed set does not match *)
let host_is subs host domain =
  host = domain || List.exists (fun sub -> host = sub ^ "." ^ domain) subs

let video_query_param url name =
  match String.index_opt url '?' with
  | None -> None
  | Some start ->
      let stop =
        Option.value (String.index_opt url '#') ~default:(String.length url)
      in
      if stop <= start then None
      else
        let key = name ^ "=" in
        let key_len = String.length key in
        sub url (start + 1) (stop - start - 1)
        |> String.split_on_char '&'
        |> List.find_map (fun part ->
               if Str_util.starts_with part key then
                 Some (sub part key_len (String.length part - key_len))
               else None)

let query_digits url name =
  Option.bind (video_query_param url name) (fun value ->
      let n = String.length value in
      let rec stop i =
        if i < n && is_digit value.[i] then stop (i + 1) else i
      in
      match stop 0 with
      | len when len > 0 -> Some (sub value 0 len)
      | _ -> None)

type video_provider =
  | Vp_youtube
  | Vp_nocookie
  | Vp_bilibili of string option (* ?p= page *)
  | Vp_vimeo
  | Vp_loom

(* cljs get-matched-video: youtube / bilibili / vimeo / loom regexes —
   the id is the first [\w-]+ in the path segment (or after ?v= for
   youtube watch links) *)
let get_matched_video url =
  let host, path = host_path_of_url url in
  let id_after prefix =
    if Str_util.starts_with path prefix then
      word_id_at path (String.length prefix)
    else None
  in
  let path_seg_id () =
    if String.length path > 1 && path.[0] = '/' then word_id_at path 1
    else None
  in
  if
    List.exists
      (host_is [ "www"; "m" ] host)
      [ "youtube.com"; "youtu.be"; "y2u.be"; "youtube-nocookie.com" ]
  then
    let nocookie = host_is [ "www"; "m" ] host "youtube-nocookie.com" in
    let id =
      match List.find_map id_after [ "/shorts/"; "/embed/"; "/v/" ] with
      | Some id -> Some id
      | None when path = "/watch" || Str_util.starts_with path "/watch?"
               || Str_util.starts_with path "/watch#" ->
          Option.bind (video_query_param path "v") (fun value -> word_id_at value 0)
      | None -> (
          match path_seg_id () with
          | Some seg -> (
              (* /<seg>?v=<id> (e.g. /watch?v=) else the seg is the id *)
              let k = 1 + String.length seg in
              if
                Str_util.starts_with
                  (sub path k (String.length path - k))
                  "?v="
              then word_id_at path (k + 3)
              else Some seg)
          | None -> None)
    in
    (match id with
     | Some id -> Some ((if nocookie then Vp_nocookie else Vp_youtube), id)
     | None -> None)
  else if host_is [ "www" ] host "bilibili.com" then
    match
      match id_after "/video/" with
      | Some _ as id -> id
      | None -> path_seg_id ()
    with
    | Some id -> Some (Vp_bilibili (query_digits url "p"), id)
    | None -> None
  else if host_is [ "www" ] host "player.vimeo.com" || host_is [ "www" ] host "vimeo.com" then
    match
      match id_after "/video/" with
      | Some _ as id -> id
      | None -> path_seg_id ()
    with
    | Some id -> Some (Vp_vimeo, id)
    | None -> None
  else if host_is [ "www" ] host "loom.com" then
    match
      match id_after "/share/" with
      | Some _ as id -> id
      | None -> id_after "/embed/"
    with
    | Some id -> Some (Vp_loom, id)
    | None -> None
  else None

let is_video_url url = Option.is_some (get_matched_video url)

type provider_hint =
  [ `youtube | `bilibili | `vimeo | `loom ]

type video_embed =
  | Ve_youtube of { id : string; start : string option; privacy_enhanced : bool }
  | Ve_iframe of string (* src *)

(* cljs video/matched-video-embed + input-video provider-hint id
   fallbacks (youtube bare 11-char, bilibili ≤15 chars, vimeo digits;
   loom gets the same bare-id treatment) *)
let input_video input hint =
  let start = query_digits input "t" in
  match get_matched_video input with
  | Some ((Vp_youtube | Vp_nocookie) as provider, id) ->
      let start =
        match start with Some _ -> start | None -> query_digits input "start"
      in
      Some (Ve_youtube { id; start; privacy_enhanced = provider = Vp_nocookie })
  | Some (Vp_bilibili page, id) ->
      Some
        (Ve_iframe
           ("https://player.bilibili.com/player.html?bvid=" ^ id
            ^ "&high_quality=1&autoplay=0"
            ^ (match page with Some p -> "&p=" ^ p | None -> "")
            ^ match start with Some s -> "&t=" ^ s | None -> ""))
  | Some (Vp_vimeo, id) ->
      Some (Ve_iframe ("https://player.vimeo.com/video/" ^ id))
  | Some (Vp_loom, id) ->
      Some (Ve_iframe ("https://www.loom.com/embed/" ^ id))
  | None -> (
      match hint with
      | Some `youtube when String.length input = 11 ->
          Some (Ve_youtube { id = input; start; privacy_enhanced = false })
      | Some `bilibili when String.length input <= 15 ->
          Some
            (Ve_iframe
               ("https://player.bilibili.com/player.html?bvid=" ^ input
                ^ "&high_quality=1&autoplay=0"))
      | Some `vimeo
        when input <> "" && String.for_all is_digit input ->
          Some (Ve_iframe ("https://player.vimeo.com/video/" ^ input))
      | Some `loom when is_word_id input ->
          Some (Ve_iframe ("https://www.loom.com/embed/" ^ input))
      | _ -> None)

(* cljs components/block/video.cljs video-width: a ", w=N" argument
   (positive int) *)
let video_width arguments =
  List.find_map
    (fun a ->
      if Str_util.starts_with a "w=" then
        let v = sub a 2 (String.length a - 2) in
        if v <> "" && String.for_all is_digit v then
          match int_of_string_opt v with
          | Some n when n > 0 -> Some n
          | _ -> None
        else None
      else None)
    arguments

let video_width_argument a = Str_util.starts_with a "w="

(* cljs components/block/video.cljs set-video-width-argument: the width
   is canonicalized directly after the URL/id and replaces every prior
   w= argument. *)
let set_video_width_argument arguments width =
  match arguments with
  | [] -> []
  | url_or_id :: more ->
      let more = List.filter (fun a -> not (video_width_argument a)) more in
      url_or_id
      ::
      (match width with
       | Some n when n > 0 -> ("w=" ^ string_of_int n) :: more
       | _ -> more)

type video_macro =
  { start : int
  ; stop : int
  ; body : string
  ; name : string
  ; arguments : string list
  }

let video_macros s =
  if not (String.contains s '{') then []
  else
  let n = String.length s in
  let find = substring_finder s in
  let rec scan i acc =
    if i >= n then List.rev acc
    else
      match Str_util.source_fence_at s i with
      | Some fence -> scan fence.stop acc
      | None when s.[i] = '`' ->
          let stop = find (i + 1) "`" in
          let newline = find (i + 1) "\n" in
          if stop > i + 1 && (newline < 0 || stop < newline) then scan (stop + 1) acc
          else scan (i + 1) acc
      | None when Str_util.starts_at s i "{{" ->
          let finish = find (i + 2) "}}" in
          if finish <= i + 2 then scan (i + 2) acc
          else
            let body = sub s (i + 2) (finish - i - 2) in
            let name, arg_str = macro_args body in
            let stop = finish + 2 in
            let acc =
              if List.mem name [ "video"; "youtube"; "vimeo"; "bilibili"; "loom" ]
              then { start = i; stop; body; name; arguments = macro_arguments arg_str } :: acc
              else acc
            in
            scan stop acc
      | None -> scan (i + 1) acc
  in
  scan 0 []

(* Rendering and source rewriting use the same occurrence order for
   macros with the same name and first argument. *)
let update_video_macro_width_in_content content ~name ~arguments ~occurrence width =
  match arguments with
  | [] -> content
  | _ when occurrence < 0 -> content
  | target_url_or_id :: _ ->
      let matching =
        List.filter
          (fun macro ->
            macro.name = name
            && (match macro.arguments with
                | first :: _ -> first = target_url_or_id
                | [] -> false))
          (video_macros content)
      in
      match List.nth_opt matching occurrence with
      | None -> content
      | Some macro ->
          sub content 0 macro.start
          ^ macro_to_text name (set_video_width_argument macro.arguments width)
          ^ sub content macro.stop (String.length content - macro.stop)

(* TODO(component): <iframe> embeds are imperative (youtube
   enablejsapi postMessage seek, plugin-loaded src) — no iframe kind *)

(* cljs youtube-video iframe + attrs; enablejsapi=1 is required for the
   timestamp seek postMessage *)
let youtube_iframe ~privacy_enhanced id start =
  (* the iframe-API driver behind Runtime.video_timestamp registers from
     the document scan — an embed alone must install it *)
  Render_libs.ensure ();
  let origin = Ui_services.nav_origin () in
  let origin_param =
    if (String.starts_with ~prefix:"https://" origin && String.length origin > 8)
       || (String.starts_with ~prefix:"http://" origin && String.length origin > 7)
    then "&origin=" ^ Ui_services.uri_encode_component origin
    else ""
  in
  let host =
    if privacy_enhanced then "www.youtube-nocookie.com" else "www.youtube.com"
  in
  let src =
    "https://" ^ host ^ "/embed/" ^ Ui_services.uri_encode_component id
    ^ "?enablejsapi=1" ^ origin_param
    ^ (match start with Some s -> "&start=" ^ s | None -> "")
  in
  D.el ~tag:"iframe"
    ~attrs:
      [ ("id", "youtube-player-" ^ id)
      ; ("credentialless", "")
      ; ("allowfullscreen", "")
      ; ( "allow"
        , "accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope; picture-in-picture; web-share" )
      ; ("referrerpolicy", "strict-origin-when-cross-origin")
      ; ("frame-border", "0")
      ; ("src", src) ]
    []

(* cljs video-embed-cp :iframe attr set — shared by every non-youtube
   provider *)
let provider_iframe src =
  (* A generic iframe can still be a privacy-enhanced YouTube player;
     install the shared timestamp bridge before one is first rendered. *)
  Render_libs.ensure ();
  D.el ~tag:"iframe"
    ~attrs:
      [ ("allow-full-screen", "allowfullscreen")
      ; ( "allow"
        , "accelerometer; autoplay; clipboard-write; encrypted-media; gyroscope" )
      ; ("framespacing", "0")
      ; ("frame-border", "no")
      ; ("border", "0")
      ; ("scrolling", "no")
      ; ("src", src) ]
    []

(* Installed by the editor layer: persist a resized width into the
   source block. Render stays dependency-free through this hook. *)
let video_width_save :
    (uuid:string -> name:string -> arguments:string list -> occurrence:int
     -> width:int option -> unit) ref =
  ref (fun ~uuid:_ ~name:_ ~arguments:_ ~occurrence:_ ~width:_ -> ())

let video_embed_parent_width ~uuid ~macro_name ~macro_id ~occurrence =
  let fallback () = max 160 (int_of_float (Ui_services.dom_viewport_width () -. 96.)) in
  try
    let matching =
      Ui_services.dom_query_all ".video-embed-block"
      |> List.filter (fun el ->
             el.Ui_services.attr "data-video-macro-name" = Some macro_name
             && el.Ui_services.attr "data-video-macro-id" = Some macro_id
             &&
             match el.Ui_services.closest ".ls-block" with
             | Some block -> block.Ui_services.attr "data-blockid" = Some uuid
             | None -> false)
    in
    let rec nth i xs =
      match xs with
      | x :: rest -> if i = 0 then Some x else nth (i - 1) rest
      | [] -> None
    in
    match nth occurrence matching with
    | Some el ->
        let container =
          match el.Ui_services.closest ".block-title-wrap" with
          | Some _ as parent -> parent
          | None -> el.Ui_services.closest ".ls-block"
        in
        (match container with
         | Some parent ->
             let _, _, w, _ = parent.Ui_services.rect () in
             if w > 1. then max 160 (int_of_float w) else fallback ()
         | None -> fallback ())
    | None -> fallback ()
  with _ -> fallback ()

(* cljs block/video-inline-segments-cp .video-embed-block +
   video-embed-cp .video-embed-shell > .video-embed-frame +
   .video-embed-resize-handle. The shell is a horizontal flex row; the
   handle's negative left margin overlays it at the frame's trailing
   edge without CSS positioning, so the same geometry works on native. *)
let video_frame_width width = max 160 (Option.value ~default:560 width)
let video_frame_height width = width * 9 / 16

let video_embed_shell ~macro_name ~macro_id ~uuid ~arguments ~occurrence
    ?width inner =
  let initial_w = video_frame_width width in
 Lui_elements.scoped (fun context ->
  let width_state = Signal.state context.Lui_ui.ui_scheduler initial_w in
  let width_s = Signal.value width_state in
  let hovered = Signal.state context.Lui_ui.ui_scheduler false in
  let resizing = Signal.state context.Lui_ui.ui_scheduler false in
  let hover_s = Signal.value hovered and resizing_s = Signal.value resizing in
  let last_plain_up = ref 0. in
  let drag_active = ref false in
  let save_width width =
    !video_width_save ~uuid ~name:macro_name ~arguments ~occurrence ~width
  in
  let drag_start_x = ref 0. in
  let drag_start_width = ref 0 in
  let drag_max_width = ref 0 in
  let drag_current_width = ref None in
  let cancel_move = ref (fun () -> ()) in
  let cancel_blur = ref (fun () -> ()) in
  let cancel_window_subscriptions () =
    let move = !cancel_move and blur = !cancel_blur in
    cancel_move := (fun () -> ());
    cancel_blur := (fun () -> ());
    move ();
    blur ()
  in
  let rec stop () =
    if !drag_active then begin
      drag_active := false;
      drag_current_width := None;
      cancel_window_subscriptions ();
      !Render_libs.embeds_input_capture_hook false;
      (Ui_services.dom_body ()).Ui_services.remove_class "is-resizing-video";
      Runtime.signal_set resizing false
    end
  and update_width x =
    if !drag_active then begin
      let upper = max 160 !drag_max_width in
      let next =
        min upper
          (max 160 (!drag_start_width + int_of_float (x -. !drag_start_x)))
      in
      drag_current_width := Some next;
      Runtime.signal_set width_state next
    end
  and on_dom_move ev = update_width ev.Ui_services.x
  and on_up detail =
    if !drag_active then begin
      if detail.Lui_protocol.x <> !drag_start_x || !drag_current_width <> None then
        update_width detail.Lui_protocol.x;
      let width = !drag_current_width in
      let start_width = !drag_start_width in
      stop ();
      match width with
      | Some next when next <> start_width -> save_width (Some next)
      | _ ->
          let now = Js.Date.now () in
          if now -. !last_plain_up < 350. then begin
            last_plain_up := 0.;
            Runtime.signal_set width_state 560;
            save_width None
          end
          else last_plain_up := now
    end
  and on_cancel _detail = stop ()
  in
  let start_resize start_x =
    if not !drag_active then begin
      drag_active := true;
      drag_start_x := start_x;
      drag_start_width := Runtime.signal_get width_state;
      drag_max_width :=
        video_embed_parent_width ~uuid ~macro_name ~macro_id ~occurrence;
      drag_current_width := None;
      Runtime.signal_set resizing true;
      (* The SDL host does not yet emit typed PointerMove to captured detail
         targets. Down/up stay typed for gesture ordering; movement uses the
         DOM window stream that both native and web hosts already provide. *)
      cancel_move :=
        (Ui_services.get ()).dom.subscribe_window_event "pointermove" on_dom_move;
      cancel_blur :=
        (Ui_services.get ()).dom.subscribe_window_event "blur" (fun _ -> stop ());
      !Render_libs.embeds_input_capture_hook true;
      (Ui_services.dom_body ()).Ui_services.add_class "is-resizing-video"
    end
  in
  Signal.on_dispose context.Lui_ui.ui_scope stop;
  (box ~style_class:"video-embed-block embed-block"
     ~container_relative_frame:`horizontal
     ~data_attrs:
       [ ("data-video-macro-name", macro_name)
       ; ("data-video-macro-id", macro_id) ]
     [ row ~style_class:"video-embed-shell" ~cross:`center ~margin_vertical:4
         ~on_pointer_enter:(fun _ -> Runtime.signal_set hovered true)
         ~on_pointer_leave:(fun _ -> Runtime.signal_set hovered false)
         [ D.el ~tag:"div" ~style_class:"video-embed-frame"
             ~attrs_signal_v:
               (D.attrs_signal
                  (Signal.map2 (fun w r -> (w, r)) width_s resizing_s)
                  (fun (w, resizing) ->
                    [ ( "style"
                      , Printf.sprintf "width:%dpx;aspect-ratio:16 / 9%s" w
                          (if resizing then ";pointer-events:none" else "") )
                    ]))
             ~ext_prop_signals:
               [ ( "width"
                 , Signal.map
                     (fun w -> Lui_protocol.StringValue (string_of_int w ^ "px"))
                     width_s )
               ; ( "height"
                 , Signal.map
                     (fun w ->
                       Lui_protocol.StringValue (string_of_int (video_frame_height w) ^ "px"))
                     width_s )
               ]
             [ inner ]
         ; box ~style_class:"video-embed-resize-handle" ~width:16 ~height:40
             ~margin_left:(-6) ~margin_right:(-10) ~pointer_capture:true
             ~data_attrs:
               [ ("role", "separator")
               ; ("aria-orientation", "vertical")
               ; ("style", "cursor:col-resize;user-select:none;touch-action:none") ]
             ~on_pointer_down:(fun detail -> start_resize detail.Lui_protocol.x)
             ~on_pointer_up:on_up
             ~on_pointer_cancel:on_cancel
             [ box ~width:6 ~height:40 ~margin_left:6 ~corner_radius:3
                 ~inert:true
                 ~background:(reactive
                   (fun h r ->
                     if h || r then "rgba(0,0,0,0.7)" else "rgba(0,0,0,0.3)")
                   hover_s resizing_s)
                 ~opacity:(reactive
                   (fun h r -> if h || r then 1. else 0.)
                   hover_s resizing_s)
                 []
             ]
         ] ]))

(* cljs macro-video-cp: provider-hint names accept bare ids; {{video}}
   requires a real URL — the warning text is literally "{{video …}}" *)
let macro_video_el ~uuid ~occurrence name arguments hint =
  match arguments with
  | url_or_id :: _ ->
      if hint <> None || looks_like_url url_or_id then
        let width = video_width arguments in
        match input_video url_or_id hint with
        | Some (Ve_youtube { id; start; privacy_enhanced }) ->
            video_embed_shell ~macro_name:name ~macro_id:url_or_id ~uuid
              ~arguments ~occurrence ?width (youtube_iframe ~privacy_enhanced id start)
        | Some (Ve_iframe src) ->
            video_embed_shell ~macro_name:name ~macro_id:url_or_id ~uuid
              ~arguments ~occurrence ?width (provider_iframe src)
        | None -> D.txt ""
      else
        D.el ~tag:"div" ~style_class:"video-embed-block embed-block"
          ~attrs:
            [ ("data-video-macro-name", name)
            ; ("data-video-macro-id", url_or_id) ]
          [ D.el ~tag:"span" ~style_class:"warning"
              ~attrs:
                [ ("title", U.t "block/invalid-url")
                ; ("style", "margin-right:4px") ]
              ~text:(macro_to_text "video" arguments)
              [] ]
  | [] ->
      if hint = None then
        (* cljs video-inline-segments-cp still wraps empty {{video}} in
           .video-embed-block so it sits on its own line under host text *)
        D.el ~tag:"div" ~style_class:"video-embed-block embed-block"
          ~attrs:
            [ ("data-video-macro-name", name)
            ; ("data-video-macro-id", "") ]
          [ D.el ~tag:"span" ~style_class:"warning"
              ~attrs:
                [ ("title", U.t "block/empty-url")
                ; ("style", "margin-right:4px") ]
              ~text:(macro_to_text "video" arguments)
              [] ]
      else D.txt ""

(* ---------- tweet embed (cljs ui/tweet-embed) ---------- *)

(* arg ≤15 chars is the id itself; else /status/(\d+) *)
let tweet_id_of arg =
  if String.length arg <= 15 then Some arg
  else
    match find_sub arg 0 "/status/" with
    | j when j >= 0 -> (
        let k = j + 8 in
        let n = String.length arg in
        let rec stop i =
          if i < n && is_digit (String.unsafe_get arg i) then stop (i + 1)
          else i
        in
        match stop k - k with
        | len when len > 0 -> Some (sub arg k len)
        | _ -> None)
    | _ -> None

(* cljs (theme= 'dark (state/sub :ui/theme)) — same resolution as
   settings_view current_mode: system-theme? (default desktop OS) then
   prefers-dark, else the stored "theme" *)
let dark_theme () =
  match Ui_services.theme_mode () with
  | "system" -> Ui_services.theme_prefers_dark ()
  | mode -> mode = "dark"

let dark_theme_cells = ref []

let dark_theme_signal scheduler =
  match List.find_opt (fun (owner, _) -> owner == scheduler) !dark_theme_cells with
  | Some (_, cell) -> Signal.value cell
  | None ->
      let cell = Signal.state scheduler (dark_theme ()) in
      dark_theme_cells := (scheduler, cell) :: !dark_theme_cells;
      Signal.value cell

let () =
  Ui_theme.on_apply (fun mode ->
    let dark = mode = "dark" in
    List.iter (fun (_, cell) -> Runtime.signal_set cell dark) !dark_theme_cells)

let tweet_iframe id =
  Lui_elements.scoped (fun context ->
    reactive
      (fun dark ->
        D.el ~tag:"iframe" ~style_class:"tweet-embed"
          ~attrs:
            [ ("credentialless", "")
            ; ( "src"
              , "https://platform.twitter.com/embed/Tweet.html?id=" ^ id
                ^ if dark then "&theme=dark" else "" )
            ; ("style", "border:0")
            ; ("loading", "lazy")
            ; ("allow", "encrypted-media; picture-in-picture")
            ; ("allow-full-screen", "allowfullscreen") ]
          ~ext_props:
            [ ("width", Lui_protocol.StringValue "100%")
            ; ("min-height", Lui_protocol.StringValue "240px") ]
          [])
      (dark_theme_signal context.Lui_ui.ui_scheduler))

(* ---------- portable plugin macro slots ---------- *)

let macro_dirty_cells = ref []

let macro_dirty_signal scheduler =
  match List.find_opt (fun (owner, _) -> owner == scheduler) !macro_dirty_cells with
  | Some (_, cell) -> Signal.value cell
  | None ->
      let cell = Signal.state scheduler 0 in
      macro_dirty_cells := (scheduler, cell) :: !macro_dirty_cells;
      Signal.value cell

let bump_macro_slots () =
  List.iter (fun (_, cell) -> Runtime.signal_set cell (Runtime.signal_get cell + 1)) !macro_dirty_cells

let () = Plugin_broker.macro_change_hook := bump_macro_slots

let portable_macro_key ~plugin ~self ~offset name arguments =
  let raw =
    Plugin_protocol.plugin_id_value plugin ^ "|" ^ self ^ "|" ^ string_of_int offset
    ^ "|" ^ name ^ "|" ^ String.concat "\n" arguments
  in
  "macro-" ^ Digest.to_hex (Digest.string raw)

let portable_renderer_candidate name arguments =
  name = "renderer" &&
  match arguments with
  | first :: _ -> String.length first > 1 && first.[0] = ':'
  | [] -> false

let portable_macro_slot ~self ~offset name arguments : t option =
  if not (portable_renderer_candidate name arguments) then None
  else
    Some
      (Lui_elements.scoped (fun context ->
         let dirty = macro_dirty_signal context.Lui_ui.ui_scheduler in
         let fired_owner = ref None in
         let leased_key = ref None in
         let release_lease () =
           match !leased_key with
           | Some (plugin, key) ->
               leased_key := None;
               Plugin_broker.release_macro_slot plugin key
           | None -> ()
         in
         Signal.on_dispose context.Lui_ui.ui_scope release_lease;
         reactive
           (fun _version ->
             match Plugin_broker.renderer_owner_session name arguments with
             | None ->
                 fired_owner := None;
                 release_lease ();
                 D.el ~tag:"span" ~style_class:"macro plugin-macro-slot-pending" []
             | Some (plugin, owner) ->
                 let key = portable_macro_key ~plugin ~self ~offset name arguments in
                 if !leased_key <> Some (plugin, key) then begin
                   release_lease ();
                   Plugin_broker.retain_macro_slot plugin key;
                   leased_key := Some (plugin, key)
                 end;
                 let owner_changed =
                   match !fired_owner with
                   | Some previous -> not (previous == owner)
                   | None -> true
                 in
                 if owner_changed then begin
                   fired_owner := Some owner;
                   !Plugin_renderer_hooks.fire_macro_hook plugin ~slot:key ~name ~arguments ~block_uuid:self
                 end;
                 let dispatch ~slot ~args =
                   !Plugin_renderer_hooks.dispatch_macro_hook plugin ~slot ~args
                 in
                 (match Plugin_broker.macro_tree_for plugin key with
                  | Some tree ->
                      row ~style_class:"plugin-macro-slot" ~container_relative_frame:`horizontal
                        ~data_attrs:[ ("data-plugin-macro-slot", key); ("data-plugin-macro-type", (match arguments with first :: _ -> first | [] -> "")) ]
                        [ (!Plugin_renderer_hooks.render_tree_hook) dispatch tree ]
                  | None -> D.el ~tag:"span" ~style_class:"macro plugin-macro-slot-pending" []))
           dirty))

(* ---------- custom macros (cljs state/get-macros) ---------- *)

(* cljs state/built-in-macros *)
let builtin_macros =
  [ ("img", "[:img.$4 {:src \"$1\" :style {:width $2 :height $3}}]") ]

let macros_of_config (cfg : Wire.t) =
  let user =
    match Wire.get cfg "macros" with
    | Some (Wire.Map kvs) ->
        List.filter_map
          (fun (k, v) ->
            match k, Wire.as_string v with
            | (Wire.Keyword n | Wire.String n | Wire.Symbol n), Some c ->
                Some (n, c)
            | _ -> None)
          kvs
    | _ -> []
  in
  (* cljs get-macros: config map merged over the built-ins *)
  user
  @ List.filter (fun (n, _) -> not (List.mem_assoc n user)) builtin_macros

(* cljs macro-util/macro-subs — positional $1..$n replacement *)
let macro_subs content arguments =
  let rec go s i = function
    | [] -> s
    | a :: rest ->
        go
          (Str_util.replace_all s ~pat:("$" ^ string_of_int i) ~rep:a)
          (i + 1) rest
  in
  go content 1 arguments

(* config.edn :macros are view state, not worker data: derive them from
   the effective config in the app model so supported config edits repaint
   mounted macro expansions without a restart or row remount. *)
let macros_sig context =
  Logseq_el.own context
    (Signal.cutoff ( = )
       (Signal.map
          (fun model -> macros_of_config model.Model.graph_config)
          (Runtime.model_signal ())))

(* ---------- inline hiccup (cljs Inline_Hiccup + hiccup->html) ---------- *)

(* 'tag#id.cls1.cls2' — hiccup id/class sugar *)
let split_tag_spec spec =
  let n = String.length spec in
  let m =
    let rec go i =
      if i >= n then n
      else match spec.[i] with '.' | '#' -> i | _ -> go (i + 1)
    in
    go 0
  in
  let tag = sub spec 0 m in
  let id = ref "" and cls = Buffer.create 8 in
  let rec go i =
    if i < n then (
      let j =
        let rec k j =
          if j >= n then n
          else match spec.[j] with '.' | '#' -> j | _ -> k (j + 1)
        in
        k (i + 1)
      in
      let piece = sub spec (i + 1) (j - i - 1) in
      (match spec.[i] with
       | '#' -> id := piece
       | '.' ->
           if Buffer.length cls > 0 then Buffer.add_char cls ' ';
           Buffer.add_string cls piece
       | _ -> ());
      go j)
  in
  go m;
  (tag, !id, Buffer.contents cls)

let hiccup_style (kvs : (Wire.t * Wire.t) list) =
  let buf = Buffer.create 32 in
  List.iter
    (fun (k, v) ->
      let name =
        match k with
        | Wire.Keyword s | Wire.String s | Wire.Symbol s -> Some s
        | _ -> None
      in
      let value =
        match v with
        | Wire.String s -> Some s
        | Wire.Int i -> Some (string_of_int i)
        | Wire.Int64 i -> Some (Int64.to_string i)
        | Wire.Float f -> Some (Printf.sprintf "%g" f)
        | Wire.Keyword s | Wire.Symbol s -> Some s
        | _ -> None
      in
      match name, value with
      | Some n, Some v ->
          if Buffer.length buf > 0 then Buffer.add_char buf ';';
          Buffer.add_string buf n;
          Buffer.add_char buf ':';
          Buffer.add_string buf v
      | _ -> ())
    kvs;
  Buffer.contents buf

let hiccup_attr_map tag kvs =
  let id = ref "" and cls = ref "" and attrs = ref [] in
  List.iter
    (fun (k, v) ->
      match k with
      | Wire.Keyword raw_name | Wire.String raw_name | Wire.Symbol raw_name -> (
          let n = String.lowercase_ascii raw_name in
          match n, v with
          | "id", Wire.String s -> id := s
          | "class", (Wire.String s | Wire.Keyword s | Wire.Symbol s) ->
              cls := s
          | "style", Wire.Map style ->
              attrs := ("style", hiccup_style style) :: !attrs
          | _, Wire.String s -> attrs := (n, s) :: !attrs
          | _, Wire.Int i -> attrs := (n, string_of_int i) :: !attrs
          | _, Wire.Int64 i -> attrs := (n, Int64.to_string i) :: !attrs
          | _, Wire.Float f -> attrs := (n, Printf.sprintf "%g" f) :: !attrs
          | _, Wire.Bool true -> attrs := (n, "") :: !attrs
          | _, (Wire.Keyword s | Wire.Symbol s) ->
              attrs := (n, s) :: !attrs
          | _, (Wire.Bool false | Wire.Nil) -> ()
          | _ -> ())
      | _ -> ())
    kvs;
  (!id, !cls, Render_html_safety.sanitize_attrs ~tag (List.rev !attrs))

let css_declarations style =
  let parts = ref [] and start = ref 0 in
  let quote = ref None and escaped = ref false and depth = ref 0 in
  let push end_ =
    parts := String.sub style !start (end_ - !start) :: !parts
  in
  String.iteri
    (fun i c ->
      if !escaped then escaped := false
      else
        match !quote, c with
        | Some _, '\\' -> escaped := true
        | Some q, closing when closing = q -> quote := None
        | Some _, _ -> ()
        | None, ('\'' | '"') -> quote := Some c
        | None, '(' -> incr depth
        | None, ')' -> depth := max 0 (!depth - 1)
        | None, ';' when !depth = 0 ->
            push i;
            start := i + 1
        | None, _ -> ())
    style;
  push (String.length style);
  List.rev !parts

let css_dimension style name =
  let want = String.lowercase_ascii name in
  List.fold_left
    (fun found part ->
      let parsed =
        match String.index_opt part ':' with
        | None -> None
        | Some i ->
            let key =
              String.lowercase_ascii
                (String.trim (String.sub part 0 i))
            in
            if key <> want then None
            else
              let raw_value =
                String.trim
                  (String.sub part (i + 1)
                     (String.length part - i - 1))
              in
              let pixels =
                String.ends_with ~suffix:"px" (String.lowercase_ascii raw_value)
              in
              let dimension_value =
                if pixels
                then String.sub raw_value 0 (String.length raw_value - 2)
                else raw_value
              in
              (match float_of_string_opt dimension_value with
               (* CSS only accepts a unitless length when it is zero. *)
               | Some f when Float.is_finite f && f >= 0. && (pixels || f = 0.) ->
                   Some (int_of_float (Float.round f))
               | _ -> None)
      in
      (match parsed with Some _ -> parsed | None -> found))
    None
    (css_declarations style)

let attr_dimension attrs name =
  match List.assoc_opt name attrs with
  | Some value -> (
      match float_of_string_opt (String.trim value) with
      | Some f when f >= 0. -> Some (int_of_float (Float.round f))
      | _ -> None)
  | None -> None

let hiccup_dimension attrs style name =
  match css_dimension style name with
  | Some _ as dimension -> dimension
  | None -> attr_dimension attrs name

(* Native raw elements have no browser image loader. Mount hiccup images
   through the typed image kind so the native host performs its normal
   fetch/decode, intrinsic measurement, and explicit geometry layout. *)
let hiccup_img_el ~cls ~attrs : t =
 Lui_elements.custom (fun context parent ->
  if Lui_ui.host context <> Lui_protocol.GenericHost then
    Lui_elements.mount context ?parent (D.el ~tag:"img" ~style_class:cls ~attrs [])
  else
    let raw_src = List.assoc_opt "src" attrs in
    let alt = List.assoc_opt "alt" attrs in
    let style = Option.value (List.assoc_opt "style" attrs) ~default:"" in
    let width = hiccup_dimension attrs style "width"
    and height = hiccup_dimension attrs style "height" in
    let loading =
      match List.assoc_opt "loading" attrs with
      | Some "lazy" -> Some `lazy_
      | Some "eager" -> Some `eager
      | _ -> None
    in
    let referrer_policy =
      match List.assoc_opt "referrerpolicy" attrs with
      | Some "no-referrer" -> Some `no_referrer
      | _ -> None
    in
    let media_src = Option.map Platform.media_url raw_src in
    let w,h = image_box width height in
    let img = image ?width ?height ~max_width:w ~max_height:h ?url:media_src ?alt ?loading
        ?referrer_policy ~style_class:cls [] in
    Lui_elements.mount context ?parent
      (if Option.is_some width && Option.is_some height then img
       else row ~width:w ~height:h ~cross:`center [img]))

let embedded_dimensions tag attrs =
  let style = Option.value (List.assoc_opt "style" attrs) ~default:"" in
  let width = hiccup_dimension attrs style "width"
  and height = hiccup_dimension attrs style "height" in
  match tag with
  | "img" -> image_box width height
  | "audio" | "video" | "iframe" ->
      Option.value width ~default:300,
      Option.value height ~default:(if tag = "audio" then 32 else 150)
  | _ -> invalid_arg "Expected an embedded media tag"

let rec hiccup_node ?(data_attrs = []) spec rest =
  let tag, spec_id, spec_cls = split_tag_spec spec in
  let tag = String.lowercase_ascii tag in
  if not (Render_html_safety.allowed_tag tag) then None
  else
    let rest, map_id, map_cls, attrs =
      match rest with
      | Wire.Map kvs :: tl ->
          let i, c, a = hiccup_attr_map tag kvs in
          (tl, i, c, a)
      | _ -> (rest, "", "", [])
    in
    let id = match map_id with "" -> spec_id | i -> i in
    let cls =
      match spec_cls, map_cls with
      | "", c | c, "" -> c
      | a, b -> a ^ " " ^ b
    in
    let attrs = if id = "" then attrs else ("id", id) :: attrs in
    Some
      (if tag = "img" then hiccup_img_el ~cls ~attrs
       else
         let media_ext_props =
           if tag <> "audio" && tag <> "video" && tag <> "iframe" then []
           else begin
             let width, height = embedded_dimensions tag attrs in
             [ "width", Lui_protocol.StringValue (Printf.sprintf "%dpx" width)
             ; "height", Lui_protocol.StringValue (Printf.sprintf "%dpx" height) ]
           end
         in
         let ext_props =
           (if data_attrs = [] then []
            else [ "data-attrs", Lui_protocol.StringValue (Lui_protocol.data_attrs_encode data_attrs) ])
           @ media_ext_props in
         D.el ~tag ~style_class:cls ~attrs ~ext_props
           (List.concat_map hiccup_child rest))

and hiccup_child w =
  match w with
  | Wire.String s -> [ D.txt s ]
  | Wire.Int i -> [ D.txt (string_of_int i) ]
  | Wire.Int64 i -> [ D.txt (Int64.to_string i) ]
  | Wire.Float f -> [ D.txt (Printf.sprintf "%g" f) ]
  | Wire.Bool b -> [ D.txt (string_of_bool b) ]
  | Wire.Nil -> []
  | Wire.Keyword s -> [ D.txt (":" ^ s) ]
  | Wire.Symbol s -> [ D.txt s ]
  | Wire.Array (Wire.Keyword spec :: rest) -> (
      match hiccup_node spec rest with
      | Some e -> [ e ]
      | None -> [])
  | Wire.Array xs | Wire.List xs | Wire.Set xs ->
      List.concat_map hiccup_child xs
  | _ -> []

(* cljs: read failure or a non-element form -> warning div *)
let hiccup_el ~data_attrs literal =
  let warn () =
    D.el ~tag:"div" ~style_class:"warning"
      ~attrs:[ ("title", U.t "block/invalid-hiccup") ]
      ~text:literal []
  in
  match (try Edn.parse literal with _ -> Wire.Nil) with
  | Wire.Array (Wire.Keyword spec :: rest) -> (
      match hiccup_node ~data_attrs spec rest with
      | Some e -> e
      | None -> warn ())
  | _ -> warn ()

(* cljs hiccup match_tag — balanced [..] scan; ']' inside a
   double-quoted string does not close *)
let hiccup_close s i =
  let n = String.length s in
  let rec go j depth quoted =
    if j >= n then -1
    else
      match String.unsafe_get s j with
      | _ when quoted -> (
          match String.unsafe_get s j with
          | '\\' when j + 1 < n -> go (j + 2) depth true
          | '"' -> go (j + 1) depth false
          | _ -> go (j + 1) depth true)
      | '"' -> go (j + 1) depth true
      | '[' -> go (j + 1) (depth + 1) quoted
      | ']' -> if depth = 1 then j else go (j + 1) (depth - 1) quoted
      | _ -> go (j + 1) depth quoted
  in
  go i 0 false

(* tag name ends at space / ] / . / # (mldoc take_till1) *)
let hiccup_tag_end s i =
  let n = String.length s in
  let rec go j =
    if j >= n then j
    else
      match String.unsafe_get s j with
      | ' ' | '\t' | '\n' | '\r' | ']' | '.' | '#' -> j
      | _ -> go (j + 1)
  in
  go i


(* ---------- matchers (return (element, chars consumed, run spec)) ---------- *)

(* Edit-mode run spec — how one matched construct's bytes decompose for
   the shared editor's run layer (deps/ui/src/editor/edit_runs.ml).
   Derived inside the same matchers as [parse] so the two can never
   disagree about what matched or how many bytes it consumed:
   - Rs_plain: the match renders as literal source text; no hidden markup.
   - Rs_atomic (display, cls): the whole byte range is one non-editable
     unit — a pill while the caret is outside, raw source while inside.
   - Rs_wrapped (open_len, close_len, re_parse, cls, show_delims):
     open/close delimiter bytes around inner content; when [re_parse] the
     inner range tokenizes again (nested emphasis), otherwise it is
     literal (code). When [show_delims] the read-mode [parse] emits the
     delimiter bytes as plain text beside the element. Read mode hides
     markup like the web does, so markdown wrappers pass [false]; the flag
     remains for callers that need the source visible in read mode. *)
type run_spec =
  | Rs_plain
  | Rs_atomic of string * string
  | Rs_page_alias of string * int * int
  | Rs_wrapped of int * int * bool * string * bool

(* One positioned match for the edit layer: [tok_start, tok_stop) are
   byte offsets into the scanned string. Gaps between tokens are plain
   text by definition. *)
type span_tok = { tok_start : int; tok_stop : int; tok_spec : run_spec }

let footnote_anchor ~back name =
  let encoded = Ui_services.uri_encode_component name in
  let own, target = if back then "fn.", "fnr." else "fnr.", "fn." in
  let marker = if back then {js|↩︎|js} else "" in
  let anchor = link ~url:"#" ~target:`self_
    ~accessibility_identifier:(own ^ encoded)
    ~data_attrs:[(if back then "data-footnote-back" else "data-footnote-ref"), name]
    ~on_press:(fun _ ->
      Option.iter (fun el -> el.Ui_services.scroll_into_view ())
        (Ui_services.dom_query ("[id=\"" ^ target ^ encoded ^ "\"]")))
    [text ~as_:`Sup ~value:(name ^ marker) []] in
  if back then Ui_components.with_props [Ui_components.Prop.font_size "14px"] anchor
  else anchor

(* refs: uuids/names of the enclosing reference chain (cljs :ref-set) —
   a ref whose target is in it renders nothing, breaking self- and
   cycle-references. self: uuid of the block/page whose title is being
   parsed; added to refs of any resolved ref's children. *)

(* cljs highlight-query-text (search-handler/highlight-exact-query): the
   first case-insensitive match of [query] in a plain text run renders as
   an unpadded <mark> *)
let highlight_segments ~query text : t list =
  let low = String.lowercase_ascii text
  and q = String.lowercase_ascii query in
  let n = String.length text and m = String.length q in
  let rec find i =
    if i + m > n then None
    else if String.sub low i m = q then Some i
    else find (i + 1)
  in
  let mark s =
    D.el ~tag:"mark"
      ~attrs:
        [ ( "style"
          , "background-color:var(--ls-page-mark-bg-color,#fef3ac);\
             color:var(--ls-page-mark-color,#262626);padding:0;\
             border-radius:0" ) ]
      [ D.txt s ]
  in
  match if m = 0 then None else find 0 with
  | None -> [ D.txt text ]
  | Some j ->
      (if j > 0 then [ D.txt (String.sub text 0 j) ] else [])
      @ [ mark (String.sub text j m) ]
      @ if j + m < n then [ D.txt (String.sub text (j + m) (n - j - m)) ] else []

type phrasing =
  | Inline of t
  | Plain of int * string
  | Code_span of int * string
  | Timestamp of int * string
  | Named_emoji of int * int * string
  | Hiccup of int * string
  | Macro of int * (int option -> t)
  | Hard_break of int
  | Display_math of int * string * string list
  | Styled of string * int * phrasing list
  | Inline_style of string * int * phrasing list

let styled_formula tex styles =
  List.fold_right (fun tag formula -> emph tag [ formula ]) styles
    (katex_el ~source_formula:true ~block:false ~display:true tex)

let rec render_phrasing ?(source_offsets = false) ?(base = 0) ~display_math_row = function
  | Inline element -> element
  | Plain (start, value) when source_offsets ->
      text ~value ~data_attrs:(read_source_attrs (base + start)) []
  | Plain (_, value) -> D.txt value
  | Code_span (start, value) ->
      if source_offsets then code_span ~source_start:(base + start) value
      else code_span value
  | Timestamp (start, value) ->
      if source_offsets then timestamp_text_el ~source_start:(base + start) value
      else timestamp_text_el value
  | Named_emoji (start, length, name) ->
      let data_attrs =
        if source_offsets then
          read_source_atomic_attrs (base + start) (base + start + length)
        else [] in
      Logseq_emoji.el ~data_attrs ~name ()
  | Hiccup (start, literal) ->
      let data_attrs =
        if source_offsets && not (String.exists (fun c -> c = '\n' || c = '\r') literal) then
          read_source_atomic_attrs (base + start) (base + start + String.length literal)
        else [] in
      hiccup_el ~data_attrs literal
  | Macro (start, render) ->
      render (if source_offsets then Some (base + start) else None)
  | Hard_break _ -> text ~value:"\n" []
  | Display_math (_, tex, []) ->
      katex_el ~display_row:display_math_row ~source_formula:true ~block:false ~display:true tex
  | Display_math (_, tex, styles) ->
      let formula = styled_formula tex styles in
      if display_math_row then
        row ~container_relative_frame:`horizontal ~main:`center ~cross:`center
          ~margin_vertical:15 [ formula ]
      else formula
  | Styled (tag, start, children) | Inline_style (tag, start, children) ->
      emph tag (List.map
        (render_phrasing ~source_offsets ~base:(base + start) ~display_math_row:false)
        children)

(* Native emphasis boxes wrap their own children. Lift line boundaries
   into the enclosing flow while preserving style on either side. *)
let rec lift_flow_boundaries ~hard_breaks = function
  | Styled (_, _, []) as piece -> [ piece ]
  | Styled (tag, start, children) ->
      let rec split run rows = function
        | [] -> List.rev (flush run rows)
        | Display_math (math_start, tex, styles) :: rest ->
            (* Center the styled formula as a unit, leaving its style
               around the formula rather than the full-width row. *)
            let styles = if tag = "mark" || tag = "del" then tag :: styles else styles in
            let math = Display_math (start + math_start, tex, styles) in
            split [] (math :: flush run rows) rest
        | Hard_break stop :: rest when hard_breaks ->
            split [] (Hard_break (start + stop) :: flush run rows) rest
        | piece :: rest -> split (piece :: run) rows rest
      and flush run rows =
        match run with [] -> rows | _ -> Styled (tag, start, List.rev run) :: rows
      in
      split [] [] (List.concat_map (lift_flow_boundaries ~hard_breaks) children)
  | piece -> [ piece ]

let display_math_prose_attr = "data-native-display-math-prose"

let read_source_row_attrs ~source_offsets stop =
  if source_offsets then [read_source_row_end_attr, string_of_int stop] else []

(* Size the column from its contents so the math rows share the same
   stretch width as the surrounding prose. *)
let display_math_rows ~source_offsets ~source_end pieces =
  let rec split run rows = function
    | [] -> List.rev (flush source_end run rows)
    | Display_math (start, tex, styles) :: rest ->
        let math =
          (* Web reserves a line box even for short equations. Match its
             56 px minimum including margins while taller images size the row. *)
          row ~main:`center ~cross:`center ~min_height:26 ~margin_vertical:15
            [ styled_formula tex styles ]
        in
        split [] (math :: flush start run rows) rest
    | piece :: rest ->
        split (render_phrasing ~source_offsets ~display_math_row:false piece :: run) rows rest
  and flush stop run rows =
    match run with
    | [] -> rows
    | _ ->
        let data_attrs = (display_math_prose_attr, "true")
                         :: read_source_row_attrs ~source_offsets stop in
        row ~flex_wrap:`wrap ~data_attrs (List.rev run) :: rows
  in
  split [] [] pieces

let hard_break_text_flow ~source_end render pieces =
  let add_line stop run lines = List.rev_append (render stop (List.rev run)) lines in
  let rec split run lines = function
    | [] -> List.rev (add_line source_end run lines)
    | Hard_break stop :: rest -> split [] (add_line stop run lines) rest
    | piece :: rest -> split (piece :: run) lines rest
  in
  column ~cross:`stretch (split [] [] pieces)

let render_native_flow ?(source_offsets = false) ~display_math_row ~hard_breaks
    ~source_end pieces =
  let text_width =
    display_math_row = `Text_width
    && List.exists (function Display_math _ -> true | _ -> false) pieces
    && List.exists
         (function
           | Inline _ | Plain _ | Code_span _ | Timestamp _ | Named_emoji _ | Hiccup _ | Macro _
           | Styled _ | Inline_style _ -> true
           | Display_math _ | Hard_break _ -> false)
         pieces
  in
  let render = List.map (render_phrasing ~source_offsets ~display_math_row:true) in
  if hard_breaks && List.exists (function Hard_break _ -> true | _ -> false) pieces then
    let line stop run =
      let data_attrs = read_source_row_attrs ~source_offsets stop in
      match run with
      | [] -> [ row ~data_attrs [ text ~value:" " [] ] ]
      | _ when text_width -> display_math_rows ~source_offsets ~source_end:stop run
      | _ ->
          let formatted = function Styled _ | Code_span _ -> true | _ -> false in
          let data_attrs =
            if List.exists formatted run then (formatted_line_attr, "true") :: data_attrs
            else data_attrs in
          [ row ~data_attrs ~flex_wrap:`wrap (render run) ]
    in
    [ hard_break_text_flow ~source_end line pieces ]
  else if text_width then
    [ column ~cross:`stretch (display_math_rows ~source_offsets ~source_end pieces) ]
  else render pieces

(* Shaped byte offsets apply only when the warning is verbatim source. *)
let macro_source_attrs source warning =
  match source with
  | Some (start, literal) when literal = warning ->
      Some (Lui_protocol.data_attrs_encode (read_source_attrs start))
  | _ -> None

let macro_source_props = function
  | Some attrs -> [ "data-attrs", Lui_protocol.StringValue attrs ]
  | None -> []

(* At a shortened run's trailing boundary, skip its hidden source bytes.
   Across inserted spaces, keep the same source boundary. Cumulative deltas
   are ordered from the latest displayed boundary to the earliest. *)
let whitespace_deltas source shown =
  let is_space c = c = ' ' || c = '\t' in
  let source_len = String.length source and shown_len = String.length shown in
  let rec skip_source_spaces i =
    if i < source_len && is_space source.[i] then skip_source_spaces (i + 1)
    else i in
  let rec scan i j deltas =
    if i = source_len && j = shown_len then Some deltas
    else if i < source_len && j < shown_len
            && (source.[i] = shown.[j] || (is_space source.[i] && is_space shown.[j]))
    then scan (i + 1) (j + 1) deltas
    else if i < source_len && is_space source.[i] then
      let next_i = skip_source_spaces (i + 1) in
      scan next_i j ((j, next_i - j) :: deltas)
    else if j < shown_len && is_space shown.[j] then
      let next_j = j + 1 in
      scan i next_j ((next_j, i - next_j) :: deltas)
    else None in
  scan 0 0 []

let unsupported_macro_source_attrs source warning =
  match source with
  | Some (start, literal) when literal <> warning ->
      Option.map (fun deltas ->
        let encoded = deltas
          |> List.map (fun (offset, delta) -> Printf.sprintf "%d:%d" offset delta)
          |> String.concat "," in
        Lui_protocol.data_attrs_encode
          ((read_source_deltas_attr, encoded) :: read_source_attrs start))
        (whitespace_deltas literal warning)
  | _ -> macro_source_attrs source warning

let function_macro_el ?source query_function expression =
  let fallback = Printf.sprintf "{{function %s}}" expression in
  let source_attrs = macro_source_attrs source fallback in
  let result_text = function
    | Wire.String text -> text
    | value -> Edn.to_string value in
  match query_function with
  | None ->
      let ext_props = macro_source_props source_attrs in
      D.el ~tag:"span" ~style_class:"warning" ~text:fallback ~ext_props []
  | Some watch ->
      Lui_elements.scoped (fun context ->
        let results = watch context expression in
        let value = function
          | Wire.Map results -> List.assoc_opt (Wire.String expression) results
          | _ -> None
        in
        let ext_prop_signals = match source_attrs with
          | Some attrs ->
              [ "data-attrs", D.reactive_text (fun results ->
                    if Option.is_none (value results) then attrs else "") results ]
          | None -> [] in
        D.el ~tag:"span"
          ~style_class_signal:(D.reactive_class (fun results ->
            if Option.is_some (value results) then "function-macro-result" else "warning")
            results)
          ~text_signal:(D.reactive_text (fun results ->
            Option.fold ~none:fallback ~some:result_text (value results)) results)
          ~ext_prop_signals [])

let markdown_image ~find s i =
  if Str_util.starts_at s i "![" then
    match find (i + 2) "](" with
    | j when j >= i + 2 -> (
        match Str_util.markdown_destination s (j + 2) with
        | Some (src, k) when src <> "" ->
            let alt = sub s (i + 2) (j - i - 2) in
            (* mldoc image metadata suffix {:height h :width w} — consumed
               (never literal) and used to reserve the box before load *)
            let meta, after =
              if Str_util.starts_at s (k + 1) "{:" then
                match find (k + 2) "}" with
                | m when m > k + 2 -> (Some (sub s (k + 2) (m - k - 2)), m + 1)
                | _ -> (None, k + 1)
              else (None, k + 1)
            in
            let meta_int key =
              match meta with
              | None -> None
              | Some m ->
                  let toks =
                    List.filter (fun t -> String.trim t <> "")
                      (String.split_on_char ' ' m)
                  in
                  let rec scan = function
                    | k1 :: v :: _ when k1 = ":" ^ key ->
                        let v = String.trim v in
                        let v =
                          if String.length v > 0 && v.[String.length v - 1] = ',' then
                            String.sub v 0 (String.length v - 1)
                          else v
                        in
                        (match float_of_string_opt v with
                         | Some f -> Some (int_of_float (Float.round f))
                         | None -> None)
                    | _ :: rest -> scan rest
                    | [] -> None
                  in
                  scan toks
            in
            Some (src, alt, meta_int "width", meta_int "height", after)
        | _ -> None)
    | _ -> None
  else None

let pdf_source src =
  Str_util.ends_with
    (String.lowercase_ascii (src |> String.split_on_char '#' |> List.hd
      |> String.split_on_char '?' |> List.hd)) ".pdf"

(* Only inspect media-shaped titles. Never mount a player or fetch an
   image just to compute an offscreen extent. *)
let media_preview_dimensions title =
  if Str_util.starts_with title "![" then
    match markdown_image ~find:(find_sub title) title 0 with
    | Some (src, _, width, height, _) when not (pdf_source src) ->
        Some (markdown_box width height (known_size (repo_cache (Runtime.repo ())) src))
    | _ -> None
  else if Str_util.starts_with title "{{" then
    match video_macros title with
    | {start=0; arguments; _} :: _ ->
        let w = video_frame_width (video_width arguments) in
        Some (w, video_frame_height w + 8)
    | _ -> None
  else if Str_util.starts_with title "[:" then
    match (try Edn.parse title with _ -> Wire.Nil) with
    | Wire.Array (Wire.Keyword spec :: rest) ->
        let tag, _, _ = split_tag_spec spec in
        if List.mem tag ["img"; "iframe"; "audio"; "video"] then
          let attrs = match rest with
            | Wire.Map kvs :: _ -> let _, _, attrs = hiccup_attr_map tag kvs in attrs
            | _ -> [] in
          Some (embedded_dimensions tag attrs)
        else None
    | _ -> None
  else None

let rec parse ?(refs = []) ?(self = "") ?(table = false) ?query_function
    ?(display_math_row = `Inline) ?(hard_breaks = false) ?(source_offsets = false)
    ?(asset_context = Preview) ?highlight s =
  let pieces = parse_phrasing ~asset_context ~refs ~self ~table ~query_function ?highlight s in
  if not Platform.desktop || display_math_row = `Inline then
    List.map (render_phrasing ~display_math_row:false) pieces
  else
    List.concat_map (lift_flow_boundaries ~hard_breaks) pieces
    |> render_native_flow ~source_offsets ~display_math_row ~hard_breaks
         ~source_end:(String.length s)

and inline_content ~in_label ~refs ~self ~table ~query_function source =
  parse_phrasing ~in_label ~refs ~self ~table ~query_function source
  |> List.map (render_phrasing ~display_math_row:false)

and parse_phrasing ?(in_label = false) ?(asset_context = Preview)
    ~refs ~self ~table ~query_function ?highlight s =
  let match_at = inline_matcher ~asset_context ~in_label ~refs ~self ~table ~query_function s in
  let els = ref [] in
  let buf = Buffer.create 64 in
  let push e = els := e :: !els in
  let push_inline e = push (Inline e) in
  let flush stop =
    if Buffer.length buf > 0 then (
      (match highlight with
       | Some query ->
           List.iter push_inline (highlight_segments ~query (Buffer.contents buf))
       | None -> push (Plain (stop - Buffer.length buf, Buffer.contents buf)));
      Buffer.clear buf)
  in
  let n = String.length s in
  let rec go i =
    if i >= n then (
      flush i;
      ())
    else
      match match_at i with
      | Some (e, len, spec) ->
          flush i;
          (match spec with
           | Rs_wrapped (o, c, _, _, true) ->
               push_inline (D.txt (sub s i o));
               push e;
               push_inline (D.txt (sub s (i + len - c) c))
           | _ -> push e);
          go (i + len)
      | None ->
          Buffer.add_char buf s.[i];
          go (i + 1)
  in
  go 0;
  List.rev !els

and inline_matcher ~asset_context ~in_label ~refs ~self ~table ~query_function s =
  let find = substring_finder s in
  let parse_inner source =
    parse_phrasing ~asset_context:(nested_asset_context asset_context)
      ~in_label ~refs ~self ~table ~query_function source in
  fun i -> match Str_util.source_fence_at s i with
  | Some fence ->
      let value = sub s fence.body_start (fence.body_end - fence.body_start) in
      Some (Inline (text ~as_:`Pre ~style_class:"code" ~value []),
            fence.stop - i, Rs_plain)
  | None ->
      match s.[i] with
      | 'l' when in_label -> None
      | '*' -> try_emphasis ~parse_inner "*" s i
      | '_' -> try_emphasis ~parse_inner "_" s i
      | '$' -> try_math s i
      | '~' -> try_paired_style ~parse_inner "~~" "del" "ed-strike" s i
      | '^' -> try_paired_style ~parse_inner "^^" "mark" "ed-hl" s i
      | '=' -> try_paired_style ~parse_inner "==" "mark" "ed-hl" s i
      | '<' -> try_lt ~parse_inner ~find s i
      | '{' -> try_macro ~in_label ~find ~refs ~self ~table ~query_function s i
      | '[' when Str_util.starts_at s i "[:" -> try_hiccup s i
      | ':' -> try_emoji s i
      | '`' -> try_code s i
      | '\n' -> Some (Hard_break i, 1, Rs_plain)
      | _ ->
          Option.map (fun (element, len, spec) -> Inline element, len, spec)
            (try_inline ~asset_context ~find ~refs ~self ~table ~query_function s i)

and try_inline ~asset_context ~find ~refs ~self ~table ~query_function s i =
  match s.[i] with
  | '[' -> try_bracket ~asset_context ~find ~refs ~self ~table ~query_function s i
  | '#' -> try_hash ~refs ~self ~table s i
  | '!' -> try_image ~find s i
  | 'h' -> try_url s i
  | 'l' when Str_util.starts_at s i "logseq://graph/" -> try_block_url s i
  | _ -> None

(* [[page]] / [label]([[page]]) / [label](url) *)
and try_bracket ~asset_context ~find ~refs ~self ~table ~query_function s i =
  let asset_reference stop =
    if i = 0 && stop = String.length s then asset_context
    else nested_asset_context asset_context in
  if Str_util.starts_at s i "[[" then
    if find (i + 2) "]]" < 0 then None else
    match Str_util.page_ref_close s (i + 2) with
    | Some j when j > i + 2 ->
        let inner = sub s (i + 2) (j - i - 2) in
        Some
          ( page_ref ~asset_reference:(asset_reference (j + 2)) ~refs ~self ~table inner
          , j + 2 - i
          , Rs_atomic (String.trim inner, "ed-page-ref") )
    | _ -> None
  else if Str_util.starts_at s i "[^" then
    (match find (i + 2) "]" with
     | j when j > i + 2 ->
         let name = sub s (i + 2) (j - i - 2) in
         if String.exists (fun c -> c = '\n' || c = '\r') name then None
         else Some (footnote_anchor ~back:false name, j + 1 - i, Rs_plain)
     | _ -> None)
  else
    match find (i + 1) "](" with
    | j when j > i + 1 && find (j + 2) ")" >= 0 -> (
        match Str_util.markdown_destination s (j + 2) with
        | Some (url, k) when url <> "" ->
            let label = sub s (i + 1) (j - i - 1) in
            let page_ref_target =
              let raw = sub s (j + 2) (k - j - 2) in
              let target_url = String.trim raw in
              let len = String.length target_url in
              if len > 4 && Str_util.starts_at target_url 0 "[["
                 && Str_util.ends_with target_url "]]"
              then
                let target = String.trim (String.sub target_url 2 (len - 4)) in
                if target = "" then None
                else
                  let target_start = j + 2 + find_sub raw 0 target_url - i in
                  Some (target, target_start, target_start + len)
              else None
            in
            (match page_ref_target with
             | Some (target, target_start, target_end) ->
                 let raw_label =
                   if String.trim label = "" then None else Some label
                 in
                 let alias_label =
                   match raw_label with
                   | None -> None
                   | Some raw ->
                       let pieces =
                         parse_phrasing ~in_label:true ~refs ~self ~table:true ~query_function raw
                       in
                       if List.for_all (function Plain _ -> true | _ -> false) pieces then
                         Some (Ref_label_plain raw)
                       else
                         Some
                           (Ref_label_rich
                              (row ~display:`contents
                                 (List.map (render_phrasing ~display_math_row:false) pieces)))
                 in
                 Some
                   ( page_ref ~asset_reference:(asset_reference (k + 1)) ?label:alias_label ~refs ~self ~table target
                   , k + 1 - i
                   , Rs_page_alias
                       (Option.value raw_label ~default:target,
                        target_start, target_end) )
             | None ->
                 (* Keep the outer link as the only navigation target. The
                    text-only tag renderer also handles stored #[[uuid]] labels. *)
                 let label_content =
                   inline_content ~in_label:true ~refs ~self ~table:true ~query_function label in
                 Some
                   ( (* The link accepts standard children. A transparent row
                        keeps rich label nodes inside the clickable link. *)
                     external_link ~label url [row ~display:`contents label_content]
                   , k + 1 - i
                   , Rs_atomic ((if label = "" then url else label), "ed-link") ))
        | _ -> None)
    | _ -> None

(* span.page-reference[data-ref] with bracket spans around a.page-ref;
   uuid targets resolve via thread-api/pull and re-parse the resolved
   title (cljs page-reference/page-reference-content). *)
and page_ref ?(tag = false) ?(asset_reference = Preview) ?label ~refs ~self ?(table = false) name =
  let name = String.trim name in
  if Wire.is_uuid_string name then
    if List.mem name refs then text []
    else if tag then resolved_tag_ref ~refs ~self name
    else resolved_ref ~asset_reference ?label ~refs ~self ~table name
  else
    (* cljs data-ref is the resolved entity uuid, not the written name *)
    Lui_elements.custom (fun context parent ->
    let cached =
      if temporal_owner self then
        match Hashtbl.find_opt temporal_name_uuid (String.lowercase_ascii name) with
        | Some u when u <> "" ->
            let icon =
              Option.bind (Hashtbl.find_opt temporal_uuid_meta u) (fun m -> m.node_icon)
            in
            Some (u, icon)
        | _ -> None
      else
      match Runtime.repo () with
      | "" -> None
      | repo ->
          let cache = repo_cache repo in
          match Hashtbl.find_opt cache.c_name_uuid (String.lowercase_ascii name) with
          | Some u when u <> "" ->
              let icon =
                Option.bind (Hashtbl.find_opt cache.c_uuid_meta u) (fun m -> m.node_icon) in
              Some (u, icon)
          | _ -> None
    in
    match cached with
    | Some (uuid, node_icon) ->
        if tag then
          Lui_elements.mount context ?parent (page_link_inner ~tag:true ~uuid ~preview:true name)
        else
          let left, right = reference_brackets context ~table (Runtime.model_signal ()) in
          let children =
            [ left
            ; page_link_inner ~tag:false ?label ~uuid ?node_icon ~preview:true name
            ; right ]
          in
          Lui_elements.mount context ?parent
            (if native_inline_parent context parent then D.fragment children
             else
               D.el ~tag:"span" ~style_class:"page-reference"
                 ~attrs:[ ("data-ref", uuid) ]
                 children)
    | None ->
        let st = name_uuid_state context ~owner:self name in
        let uuid_sig = (Signal.value st) in
        if tag then
          Lui_elements.mount context ?parent (page_link ~tag:true ~uuid_sig ~preview:true name)
        else
          let left, right = reference_brackets context ~table (Runtime.model_signal ()) in
          let children =
            [ left
            ; reactive (fun uuid ->
                let cache = repo_cache (Runtime.repo ()) in
                let node_icon = Option.bind (Hashtbl.find_opt cache.c_uuid_meta uuid)
                  (fun meta -> meta.node_icon) in
                page_link ~tag:false ?label ~uuid_sig ?node_icon ~preview:true name) uuid_sig
            ; right ]
          in
          Lui_elements.mount context ?parent
            (if native_inline_parent context parent then D.fragment children
             else
               D.el ~tag:"span" ~style_class:"page-reference"
                 ~attrs_signal_v:
                   (Logseq_el.attrs_signal uuid_sig
                      (fun u -> [ ("data-ref", if u = "" then name else u) ]))
                 children))

(* [[uuid]] — resolved via thread-api/pull.  cljs drops the
   .page-reference chrome when the uuid does not resolve: the row is just
   a bare a.page-ref.broken holding the literal [[uuid]] text.  Resolved
   pages render their title as plain text; block titles are re-parsed
   with the ref chain extended. *)
and resolved_ref ~asset_reference ?label ~refs ~self ?(table = false) uuid : t =
  Lui_elements.custom (fun context parent ->
    let alias_label = label in
    let model_source = Runtime.model_signal () in
    (* Seed both the enclosing block and the target even when the chain is
       empty; otherwise a nested target's self-reference expands once before
       being suppressed. *)
    let child_refs = self :: uuid :: refs in
    let native = Lui_ui.host context = Lui_protocol.GenericHost in
    let link_target = if native then None else Some `self_ in
    let link_props =
      if native then reference_hover
      else Ui_components.Prop.position `relative :: reference_hover
    in
    let inline_parent = native_inline_parent context parent in
    let render_meta { title; is_page; is_math; node_icon; asset; hl_page } =
      match asset with
      | Some b when b.Model.block_asset_type <> None ->
          render_asset asset_reference uuid b
      | _ ->
      (* data-ref/data-uuid/tabindex/draggable are delegated-event +
         dnd hooks (a.page-ref) *)
      let data_ref =
        if title = "" then uuid else String.lowercase_ascii title
      in
      if title = "" && alias_label = None then
        (* pull in flight — keep the chrome so the row does not shift *)
        text ~style_class:"page-reference"
          ~data_attrs:[ ("data-ref", data_ref) ] []
      else if title = uuid then
        Ui_components.with_props
          [ Ui_components.Prop.position `relative ]
          (link ~url:"#" ?target:link_target
             ~style_class:"page-ref broken"
             ~data_attrs:[ ("data-uuid", uuid); ("tabindex", "0")
                         ; ("draggable", "true") ]
             ~text:("[[" ^ uuid ^ "]]") [])
      else
        (* .page-reference:hover in lui-core.css carries the hover bg;
           a typed HoverBackground prop cannot reach a dom node *)
        let hl_prefix =
          match hl_page with
          | Some p ->
              [ text ~key:"hlp" ~style_class:"hl-page"
                  [ text ~key:"hlps" ~as_:`Strong
                      ~value:("P" ^ string_of_int p ^ " ") [] ] ]
          | None -> []
        in
        let prefix = List.map reference_icon (Option.to_list node_icon) @ hl_prefix in
        let link_text, link_children =
          match prefix, alias_label with
          | [], Some (Ref_label_plain label) -> Some label, []
          | [], None when is_page -> Some title, []
          | _, Some (Ref_label_plain label) -> None, prefix @ [ text ~value:label [] ]
          | _, Some (Ref_label_rich content) -> None, prefix @ [ content ]
          | _, None when is_page -> None, prefix @ [ text ~value:title [] ]
          | _, None ->
              let content value =
                row ~display:`contents
                  (if is_math then [ katex_el ~block:false ~display:false value ]
                   else inline_content ~in_label:true ~refs:child_refs ~self:uuid ~table
                     ~query_function:None value) in
              let body =
                if not (String.contains title '\n') then [content title]
                else
                  let full model =
                    Wire.get model.Model.graph_config "ui/show-full-blocks?" = Some (Wire.Bool true) in
                  [ reactive ~equal:(fun a b -> full a = full b)
                      (fun model -> content (if full model then title else first_line title))
                      model_source ]
              in
              None, prefix @ body
        in
        let reference_link =
          Ui_components.with_props link_props
            (link ~cross:`center ~url:"#" ?target:link_target
               ~style_class:"preview-ref-link page-ref"
               ~foreground:"var(--lx-accent-11, var(--ls-link-text-color))"
               ~data_attrs:([ ("data-uuid", uuid); ("tabindex", "0")
                            ; ("draggable", "true")
                            ; ("data-ref", data_ref) ]
                            @ if Option.is_some hl_page then ["data-pdf-annotation", "true"] else [])
               ?text:link_text link_children)
        in
        let left, right = reference_brackets context ~table model_source in
        let children = [ left; reference_link; right ] in
        if inline_parent then D.fragment children
        else
          D.el ~tag:"span" ~style_class:"page-reference"
            ~attrs:
              [ ("data-ref", data_ref)
              ; ("style", "border-radius:4px;transition:background 0.15s")
              ]
            children
    in
    let cached =
      if temporal_owner self then Hashtbl.find_opt temporal_uuid_meta uuid
      else
      match Runtime.repo () with
      | "" -> None
      | repo -> Hashtbl.find_opt (repo_cache repo).c_uuid_meta uuid
    in
    let view =
      match cached with
      | Some meta -> render_meta meta
      | None ->
          let st =
            uuid_meta_state context uuid ~fallback:(plain_ref_meta "" true false)
              ~miss:(Some (plain_ref_meta uuid true false)) ~owner:self ()
          in
          reactive render_meta (Signal.value st)
    in
    Lui_elements.mount context ?parent view)

(* Table titles display resolved tags as text, like master, while
   inline tags in blocks remain links. *)
and resolved_tag_ref ~refs ~self ?(table = false) ?(preview = false) uuid : t =
 Lui_elements.scoped (fun context ->
  ignore refs;
  let cached =
    if temporal_owner self then Hashtbl.find_opt temporal_uuid_meta uuid
    else
    match Runtime.repo () with
    | "" -> None
    | repo -> Hashtbl.find_opt (repo_cache repo).c_uuid_meta uuid
  in
  let native = Lui_ui.host context = Lui_protocol.GenericHost in
  let link_target = if native then None else Some `self_ in
  let wrap_tag el =
    Ui_components.tag_link_appearance ~in_block:true
      (if native then el else Ui_components.with_props [ Ui_components.Prop.position `relative ] el)
  in
  match cached with
  | Some { title = n; _ } ->
      if table then text ~value:("#" ^ n) []
      else
        wrap_tag
          (link ~url:"#" ?target:link_target
             ~style_class:(if preview then "preview-ref-link tag" else "tag")
             ~foreground:Ui_components.tag_link_foreground
             ~data_attrs:[ ("data-uuid", uuid); ("tabindex", "0")
                         ; ("data-ref", String.lowercase_ascii n) ]
             ~text:("#" ^ n) [])
  | None ->
      let st =
        uuid_meta_state context uuid ~fallback:(plain_ref_meta uuid false false) ~owner:self ()
      in
      let title_sig = (Signal.value st) in
      if table then
        text ~value:(reactive (fun meta -> "#" ^ meta.title) title_sig) []
      else
        wrap_tag
          (link ~url:"#" ?target:link_target
             ~style_class:(if preview then "preview-ref-link tag" else "tag")
             ~data_attrs:
               (reactive
                  (fun { title = n; _ } ->
                    [ ("data-uuid", uuid); ("tabindex", "0")
                    ; ("data-ref", String.lowercase_ascii n) ])
                  title_sig)
             [ text ~value:(reactive (fun meta -> "#" ^ meta.title) title_sig)
                 ~foreground:Ui_components.tag_link_foreground [] ]))

and macro_warning_el value =
  (* cljs emits div.warning: a block box even inside inline title flow.
     Native inline flow is flex-like, so the typed full-width constraint is
     what makes surrounding text wrap before and after the warning. *)
  D.el ~tag:"div" ~style_class:"warning"
    ~ext_props:[ ("width", Lui_protocol.StringValue "100%") ]
    [ text ~value [] ]

and zotero_warning_el value =
  D.el ~tag:"p" ~style_class:"warning"
    ~ext_props:[ ("width", Lui_protocol.StringValue "100%") ]
    [ text ~value [] ]

and zotero_config_sig context =
  Logseq_el.own context
    (Signal.cutoff ( = )
       (Signal.map
          (fun model -> Wire.get model.Model.graph_config "zotero/settings-v2")
          (Runtime.model_signal ())))

and zotero_profile_name config =
  let names =
    match config with
    | Some (Wire.Map kvs) ->
        List.filter_map
          (fun (key, _) ->
            match key with
            | Wire.String name | Wire.Keyword name | Wire.Symbol name -> Some name
            | _ -> None)
          kvs
    | _ -> []
  in
  let stored =
    match Ui_services.storage_get "setting-profile" with
    | Some value -> Some (Ui_services.storage_unquote value)
    | None -> None
  in
  match stored with
  | Some profile when List.mem profile names -> profile
  | _ ->
      if List.mem "default" names then "default"
      else match names with
      | profile :: _ -> profile
      | [] -> "default"

and zotero_setting config key =
  match config with
  | Some ((Wire.Map _) as settings) ->
      let profile = zotero_profile_name config in
      (match Wire.get settings profile with
       | Some profile_map -> Wire.map_get_string profile_map key
       | None -> None)
  | _ -> None

and zotero_edn_string value =
  try match Edn.parse value with
  | Wire.String parsed -> parsed
  | _ -> value
  with _ -> value

and zotero_join base leaf =
  if Str_util.ends_with base "/" then base ^ leaf else base ^ "/" ^ leaf

and zotero_has_parent_segment path =
  String.split_on_char '/' path
  |> List.concat_map (String.split_on_char '\\')
  |> List.exists (fun segment -> segment = "..")

and zotero_url_encode path =
  let bytes = Fuzzy.utf8_bytes path in
  let buf = Buffer.create (String.length bytes) in
  String.iter
    (fun c ->
      let code = Char.code c in
      if
        (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')
        || (c >= '0' && c <= '9')
        || c = '-' || c = '.' || c = '_' || c = '~' || c = '/' || c = ':'
      then Buffer.add_char buf c
      else Buffer.add_string buf (Printf.sprintf "%%%02X" code))
    bytes;
  Buffer.contents buf

and zotero_windows_drive_path path =
  String.length path >= 3
  &&
  (let c = path.[0] in
   ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z'))
   && path.[1] = ':' && (path.[2] = '/' || path.[2] = '\\'))

and zotero_file_url path =
  let windows_drive = zotero_windows_drive_path path in
  let normalized =
    if windows_drive then Str_util.replace_all path ~pat:"\\" ~rep:"/" else path
  in
  if windows_drive then "file:///" ^ zotero_url_encode normalized
  else "file://" ^ zotero_url_encode normalized

and zotero_open_button full_path =
  Ui_components.button ~key:("zotero-open-" ^ full_path) ~variant:`primary ~size:`sm
    ~text:(U.t "ui/open") ~label:(U.t "ui/open")
    ~on_press:(fun _ ->
      let lower = String.lowercase_ascii full_path in
      if Str_util.ends_with lower "pdf" then !zotero_pdf_press ~path:full_path
      else Ui_services.env_open_url full_path)
    []

and zotero_imported_file_el arguments : t =
 Lui_elements.scoped (fun context ->
  let config_sig = zotero_config_sig context in
  (reactive
     (fun config ->
       match arguments with
       | item_key :: filename :: _ -> (
           match zotero_setting config "zotero-data-directory" with
           | Some directory when String.trim directory <> "" ->
               let filename = zotero_edn_string filename in
               if zotero_has_parent_segment filename then D.txt ""
               else
                 zotero_open_button
                   (zotero_file_url
                      (zotero_join (zotero_join (zotero_join directory "storage") item_key) filename))
           | _ -> zotero_warning_el (U.t "zotero/imported-file-warning"))
       | _ -> D.txt "")
     config_sig))

and zotero_linked_file_el arguments : t =
 Lui_elements.scoped (fun context ->
  let config_sig = zotero_config_sig context in
  (reactive
     (fun config ->
       match arguments with
       | path :: _ -> (
           match zotero_setting config "zotero-linked-attachment-base-directory" with
           | Some directory when String.trim directory <> "" ->
               let path = zotero_edn_string path in
               let leaf =
                 if Str_util.starts_with path "attachments:" then
                   String.sub path 12 (String.length path - 12)
                 else path
               in
               if zotero_has_parent_segment leaf then D.txt ""
               else zotero_open_button (zotero_file_url (zotero_join directory leaf))
           | _ -> zotero_warning_el (U.t "zotero/linked-file-warning"))
       | _ -> D.txt "")
     config_sig))

and macro_el ~refs ~self ?table ?query_function ?video_occurrence ?macro_offset ?source body =
  render_macro ~in_label:false ~refs ~self ?table ?query_function ?video_occurrence ?macro_offset ?source body

and render_macro ~in_label ~refs ~self ?(table = false) ?query_function ?(video_occurrence = 0) ?(macro_offset = 0) ?source body =
  let name, arg_str = macro_args body in
  let arguments = macro_arguments arg_str in
  match name with
  | "cloze" ->
      let answer, cue = cloze_answer_cue arg_str in
      cloze_el (inline_content ~in_label ~refs ~self ~table ~query_function answer) cue
  | "query" -> macro_warning_el (U.t "block.macro/query-deprecated")
  | "namespace" ->
      macro_warning_el
        (U.tf "block.macro/namespace-deprecated" [ U.t "library/title" ])
  | "zotero-imported-file" -> zotero_imported_file_el arguments
  | "zotero-linked-file" -> zotero_linked_file_el arguments
  | "youtube" -> macro_video_el ~uuid:self ~occurrence:video_occurrence name arguments (Some `youtube)
  | "vimeo" -> macro_video_el ~uuid:self ~occurrence:video_occurrence name arguments (Some `vimeo)
  | "bilibili" -> macro_video_el ~uuid:self ~occurrence:video_occurrence name arguments (Some `bilibili)
  | "loom" -> macro_video_el ~uuid:self ~occurrence:video_occurrence name arguments (Some `loom)
  | "video" -> macro_video_el ~uuid:self ~occurrence:video_occurrence name arguments None
  | "youtube-timestamp" -> (
      (* cljs: parse failure renders nothing *)
      match arguments with
      | ts :: _ -> (
          match parse_timestamp ts with
          | Some seconds -> timestamp_el seconds
          | None -> D.txt "")
      | [] -> D.txt "")
  | "function" ->
      (* cljs macro-function-fallback-cp: (format "{{function %s}}"
         (first arguments)) — nil/empty first arg becomes "null" *)
      let arg =
        match arguments with
        | x :: _ when String.trim x <> "" -> x
        | _ -> "null"
      in
      function_macro_el ?source query_function arg
  | "tweet" | "twitter" -> (
      match arguments with
      | arg :: _ ->
          if table then D.txt (Printf.sprintf "{{twitter %s}}" arg)
          else (
            match tweet_id_of arg with
            | Some id -> tweet_iframe id
            | None -> D.txt "")
      | [] -> D.txt "")
  | _ ->
      if not table then
        (match portable_macro_slot ~self ~offset:macro_offset name arguments with
         | Some slot -> slot
         | None -> macro_else_el ~in_label ~refs ~self ~table ~query_function ?source name arguments)
      else macro_else_el ~in_label ~refs ~self ~table ~query_function ?source name arguments

(* cljs macro-else-cp + render-macro — user macros from config.edn
   :macros render their expanded content through the inline renderer;
   unknown names keep the literal {{name args}} inside a warning *)
and macro_else_el ~in_label ~refs ~self ~table ~query_function ?source name arguments : t =
 Lui_elements.scoped (fun context ->
  let ms_sig = macros_sig context in
  let fallback = macro_to_text name arguments in
  let ext_props = macro_source_props (unsupported_macro_source_attrs source fallback) in
  (reactive
     (fun ms ->
       match List.assoc_opt name ms with
       | Some content ->
           D.el ~tag:"span" ~style_class:"macro"
             ~attrs:
               [ ("data-macro-name", name); ("style", "display:inline") ]
             (inline_content ~in_label ~refs ~self ~table ~query_function (macro_subs content arguments))
       | None ->
           D.el ~tag:"div" ~style_class:"macro"
             ~attrs:[ ("data-macro-name", name) ]
             [ D.el ~tag:"span" ~style_class:"warning"
                 ~attrs:
                   [ ( "title"
                     , U.tf "block.macro/unsupported-name" [ name ] ) ]
                 ~text:fallback ~ext_props
                 [] ])
     ms_sig))

(* [:tag {:attrs} children] — cljs Inline_Hiccup; the tag is checked
   against the raw-html whitelist before the vector is read *)
and try_hiccup s i =
  match hiccup_tag_end s (i + 2) with
  | te when te > i + 2 -> (
      let spec = sub s (i + 2) (te - i - 2) in
      let tag, _, _ = split_tag_spec spec in
      if Render_html_safety.allowed_tag (String.lowercase_ascii tag) then
        match hiccup_close s i with
        | j when j > i ->
            let literal = sub s i (j + 1 - i) in
            Some (Hiccup (i, literal), j + 1 - i, Rs_atomic (literal, "ed-hiccup"))
        | _ -> None
      else None)
  | _ -> None

(* #[[page]] / #tag *)
and try_hash ~refs ~self ~table s i =
  if Str_util.starts_at s i "#[[" then
    match Str_util.page_ref_close s (i + 3) with
    | Some j when j > i + 3 ->
        let inner = sub s (i + 3) (j - i - 3) in
        if Wire.is_uuid_string inner then
          let tag = resolved_tag_ref ~refs ~self ~table ~preview:true inner in
          Some
            ( tag
            , j + 2 - i
            , Rs_atomic (inner, "ed-tag ed-tag-ref") )
        else
          Some
            ( (if table then text ~value:("#" ^ inner) []
               else page_ref ~tag:true ~refs ~self inner)
            , j + 2 - i
            , Rs_atomic ("#" ^ inner, "ed-tag") )
    | _ -> None
  else
    let n = String.length s in
    let is_tag_char c =
      (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
      || (c >= '0' && c <= '9')
      || List.mem c [ '-'; '_'; '/'; '?'; '&'; '='; '.' ]
    in
    let rec stop j =
      if j >= n || not (is_tag_char s.[j]) then j else stop (j + 1)
    in
    let j = stop (i + 1) in
    if j = i + 1 then None
    else
      let raw = sub s (i + 1) (j - i - 1) in
      (* strip trailing punctuation that is surely not part of the tag *)
      let k =
        let rec trim k =
          if k > 0 && List.mem raw.[k - 1] [ '.'; '?'; '!'; ','; ';' ]
          then trim (k - 1)
          else k
        in
        trim (String.length raw)
      in
      if k = 0 then None
      else if i > 0 && s.[i - 1] = '[' && j < n && s.[j] = ']' then
        (* [#A] priority marker — cljs renders it as literal text; the
           tag surfaces in .block-tags instead of an inline link *)
        None
      else
        let name = sub raw 0 k in
        let tag =
          if table then text ~value:("#" ^ name) []
          else (Lui_elements.scoped (fun context ->
            let st = name_uuid_state context ~owner:self name in
            page_link ~tag:true ~uuid_sig:(Signal.value st) ~preview:true name))
        in
        Some (tag, k + 1, Rs_atomic ("#" ^ name, "ed-tag"))

(* ![alt](src) *)
and try_image ~find s i =
  match markdown_image ~find s i with
  | None -> None
  | Some (src, alt, width, height, after) ->
      let el = if pdf_source src then pdf_link_el ~src ~alt else image_el ~src ~alt ~width ~height in
      Some (el, after - i, Rs_atomic (alt, "ed-image"))

(* `code` *)
and try_code s i =
  match find_sub s (i + 1) "`" with
  | j when j > i + 1 ->
      Some
        ( Code_span (i + 1, sub s (i + 1) (j - i - 1))
        , j + 1 - i
        , Rs_wrapped (1, 1, false, "ed-code", false) )
  | _ -> None

(* Markdown bold and italic use the same delimiter scan for * and _. *)
and try_emphasis ~parse_inner marker s i =
  let word = function 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' -> true | _ -> false in
  let doubled = marker ^ marker in
  let delim, tag, cls =
    if Str_util.starts_at s i doubled then doubled, "b", "ed-bold"
    else marker, "i", "ed-italic"
  in
  let len = String.length delim in
  if marker = "_" && i > 0 && word s.[i - 1] then None
  else match find_sub s (i + len) delim with
  | j when j > i + len
           && (marker <> "_" || j + len = String.length s || not (word s.[j + len])) ->
      let children = parse_inner (sub s (i + len) (j - i - len)) in
      Some (Styled (tag, i + len, children), j + len - i, Rs_wrapped (len, len, true, cls, false))
  | _ -> None

(* ~~strike~~, ^^highlight^^ and ==highlight== *)
and try_paired_style ~parse_inner delim tag cls s i =
  if Str_util.starts_at s i delim then
    match find_sub s (i + 2) delim with
    | j when j > i + 2 ->
        let children = parse_inner (sub s (i + 2) (j - i - 2)) in
        Some (Styled (tag, i + 2, children), j + 2 - i, Rs_wrapped (2, 2, true, cls, false))
    | _ -> None
  else None

(* $$..$$ / $..$ — inline math is line-local like mldoc; displayed math
   may span lines. *)
and try_math s i =
  if Str_util.starts_at s i "$$" then
    match find_sub s (i + 2) "$$" with
    | j when j > i + 2 ->
        let tex = sub s (i + 2) (j - i - 2) in
        Some (Display_math (i, tex, []), j + 2 - i, Rs_atomic (tex, "ed-latex"))
    | _ -> None
  else
    match find_sub s (i + 1) "$" with
    | j when j > i + 1 ->
        let tex = sub s (i + 1) (j - i - 1) in
        if String.exists (fun c -> c = '\n' || c = '\r') tex then None
        else
          Some
            (Inline (katex_el ~source_formula:true ~block:false ~display:false tex), j + 1 - i,
             Rs_atomic (tex, "ed-latex"))
    | _ -> None

(* {{macro ...}} *)
and try_macro ~in_label ~find ~refs ~self ~table ~query_function s i =
  if Str_util.starts_at s i "{{" then
    match find (i + 2) "}}" with
    | j when j > i + 2 ->
        let start = i + 2 in
        let name, args = macro_args (sub s start (j - start)) in
        let j = if name = "function" then function_macro_end s start j else j in
        let body = sub s start (j - start) in
        let len = j + 2 - i in
        let piece =
          Macro (i, fun start ->
            let source = Option.map (fun start -> start, sub s i len) start in
            render_macro ~in_label ~refs ~self ~table ?query_function ~macro_offset:i ?source body) in
        let label = "{{" ^ name ^ "}}" in
        let display =
          match name with
          | "video" | "twitter" | "tweet" ->
              (match macro_arguments args with
               | url :: _ when looks_like_url url -> url
               | _ -> label)
          | _ -> label
        in
        Some (piece, len, Rs_atomic (display, "ed-macro"))
    | _ -> None
  else None

(* <tag>x</tag> / <day> / <br> *)
and try_lt ~parse_inner ~find s i =
  match try_date ~find s i with
  | Some _ as hit -> hit
  | None -> (
      match try_html_tag ~parse_inner ~find s i with
      | Some hit -> Some hit
      | None ->
          if Str_util.starts_at s i "<br>" then
            Some (Inline (text ~value:"\n" []), 4, Rs_atomic ("br", "ed-br"))
          else if Str_util.starts_at s i "<br/>" then
            Some (Inline (text ~value:"\n" []), 5, Rs_atomic ("br", "ed-br"))
          else None)

(* <2026-09-27 Sun ...> — date starting with a digit *)
and try_date ~find s i =
  if i + 10 < String.length s
     && is_digit s.[i + 1] && is_digit s.[i + 2] && is_digit s.[i + 3]
     && is_digit s.[i + 4] && s.[i + 5] = '-' && is_digit s.[i + 6]
     && is_digit s.[i + 7] && s.[i + 8] = '-' && is_digit s.[i + 9]
     && is_digit s.[i + 10]
  then
    match find (i + 10) ">" with
    | j when j > i + 10 ->
        let len = j + 1 - i in
        Some (Timestamp (i, sub s i len), len, Rs_plain)
    | _ -> None
  else None

(* <u>x</u> <ins>x</ins> etc — small whitelist *)
and try_html_tag ~parse_inner ~find s i =
  let open_tags =
    [ "u"; "ins"; "del"; "s"; "mark"; "b"; "i"; "em"; "strong"; "code"
    ; "sup"; "sub"; "small"; "kbd" ]
  in
  let try_one t =
    let open_len = String.length t + 2 in
    if Str_util.starts_at s i ("<" ^ t ^ ">") then
      let close = "</" ^ t ^ ">" in
      match find (i + open_len) close with
      | j when j >= i + open_len ->
          let inner = sub s (i + open_len) (j - i - open_len) in
          let dom_tag = match t with "ins" -> "u" | "s" -> "del" | x -> x in
          let start = i + open_len in
          let children = parse_inner inner in
          let piece =
            match dom_tag with
            | "b" | "strong" | "i" | "em" | "u" | "del" | "mark" ->
                Styled (dom_tag, start, children)
            (* Keep line breaks and display math inside these inline wrappers. *)
            | _ -> Inline_style (dom_tag, start, children)
          in
          Some
            ( piece
            , j + String.length close - i
            , Rs_wrapped (open_len, String.length close, true, "ed-" ^ t, false) )
      | _ -> None
    else None
  in
  List.find_map try_one open_tags

(* :emoji: *)
and try_emoji s i =
  let n = String.length s in
  let is_name_char c =
    (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
    || List.mem c [ '_'; '+'; '-' ]
  in
  let rec stop j = if j < n && is_name_char s.[j] then stop (j + 1) else j in
  let j = stop (i + 1) in
  if j < n && s.[j] = ':' && j - i - 1 >= 1 && j - i - 1 <= 32 then
    let name = sub s (i + 1) (j - i - 1) in
    let length = j + 1 - i in
    (* Only emoji-mart ids/aliases are inline emoji. Unknown shortcodes —
       including numeric clock fragments such as :44: — remain ordinary
       source text rather than becoming a zero-width emoji element. *)
    match (try Emoji_mart.emoji_shortcode_id name with _ -> None) with
    | Some resolved ->
        Some (Named_emoji (i, length, resolved), length, Rs_atomic (":" ^ name ^ ":", "ed-emoji"))
    | None ->
        (* Keep the candidate opaque to nested inline markup: underscores or
           other delimiter characters inside an unknown shortcode are source
           text, not emphasis markers. *)
        Some (Plain (i, ":" ^ name ^ ":"), length, Rs_plain)
  else None

(* s renders as one bare text node when no inline markup fires —
   callers use the result to emit ~text: (a direct DOM text node, like
   cljs) instead of span.lui-text children, which Playwright :text-is
   requires *)
and plain_text ?(refs = []) ?(self = "") ?(allow_newlines = false) s =
  let match_at = inline_matcher ~asset_context:Preview ~in_label:false ~refs ~self ~table:false ~query_function:None s in
  let n = String.length s in
  let rec go i =
    if i >= n then Some s
    else if allow_newlines && s.[i] = '\n' then go (i + 1)
    else
      match match_at i with
      | Some (Plain _, len, Rs_plain) -> go (i + len)
      | Some _ -> None
      | None -> go (i + 1)
  in
  go 0

and try_block_url s i =
  let start = i + String.length "logseq://graph/" in
  let rec graph_end j =
    if j = String.length s then None
    else match s.[j] with
      | '?' when j > start && Str_util.starts_at s j "?block-id=" -> Some j
      | ' ' | '\t' | '\n' | '\r' | '?' | '#' -> None
      | _ -> graph_end (j + 1)
  in
  Option.bind (graph_end start) (fun j ->
    let id_start = j + String.length "?block-id=" in
    let stop = id_start + 36 in
    let at_end = stop = String.length s ||
      (stop < String.length s && match s.[stop] with
       | ' ' | '\t' | '\r' | '\n' | ')' | ']' | '"' | '.' | ',' | ';' | ':' | '!' -> true
       | _ -> false) in
    if not at_end then None else
    let uuid = sub s id_start 36 in
    if not (Wire.is_canonical_uuid_string uuid) then None else
    let url = sub s i (stop - i) in
    let graph = sub s start (j - start) in
    let element = Lui_elements.scoped (fun _ ->
      if graph = Ui_services.uri_encode_component (Runtime.short_graph_name (Runtime.repo ()))
         || (Wire.is_canonical_uuid_string graph && !Runtime.current_graph_uuid = Some graph) then
        page_link ~tag:false ~label:(Ref_label_plain url) uuid
      else external_link ~label:url url [ D.txt url ])
    in
    Some (element, stop - i, Rs_atomic (url, "ed-url")))

(* bare http(s):// url *)
and try_url s i =
  if Str_util.starts_at s i "http://" || Str_util.starts_at s i "https://" then (
    let n = String.length s in
    let rec stop j =
      if j >= n || List.mem s.[j] [ ' '; '\t'; '\n'; ')'; ']'; '"' ] then j
      else stop (j + 1)
    in
    let j = stop i in
    let url = sub s i (j - i) in
    Some
      (external_link ~label:url url [ D.txt url ], j - i, Rs_atomic (url, "ed-url")))
  else None

(* Parse before separating heading and body. Newlines inside atomic
   constructs (such as math) belong to the construct. *)
let heading_lines ~asset_context ~self ?query_function ?highlight s =
  let pieces = parse_phrasing ~asset_context ~refs:[] ~self ~table:false ~query_function ?highlight s
    |> List.concat_map (lift_flow_boundaries ~hard_breaks:true) in
  let render = List.map (render_phrasing ~display_math_row:Platform.desktop) in
  let rec split head = function
    | [] -> render (List.rev head), None
    | Hard_break _ :: body ->
        let body =
          if Platform.desktop then
            render_native_flow ~display_math_row:`Text_width ~hard_breaks:true
              ~source_end:(String.length s) body
          else render body
        in
        render (List.rev head), Some body
    | piece :: rest -> split (piece :: head) rest
  in
  split [] pieces

(* Edit-mode token scan over [s]: the same matcher table as [parse],
   returning positioned span tokens instead of elements (the element is
   still constructed — a cheap closure, no DOM work at match time — and
   dropped). Ref resolution is irrelevant to source splitting, so
   refs/self stay empty. Gaps between tokens are literal plain text. *)
let match_tokens s : span_tok list =
  let match_at = inline_matcher ~asset_context:Preview ~in_label:false ~refs:[] ~self:"" ~table:false ~query_function:None s in
  let n = String.length s in
  let rec go i acc =
    if i >= n then List.rev acc
    else
      match match_at i with
      | Some (_, len, tok_spec) ->
          go (i + len) ({ tok_start = i; tok_stop = i + len; tok_spec } :: acc)
      | None -> go (i + 1) acc
  in
  go 0 []
