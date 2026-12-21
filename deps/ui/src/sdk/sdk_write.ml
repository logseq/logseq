(* Write-side logseq.api methods — implemented on apply-outliner-ops. *)

open Promise_ext
open Sdk_util

let apply_op = Sdk_util.apply_op ~origin:Sdk
let apply_ops ops opts = apply_ops_for_repo ~origin:Sdk (repo ()) ops opts

let opt_bool name (opts : Wire.t) =
  match Wire.get opts name with
  | Some (Wire.Bool b) -> b
  | _ -> false

let opt_string name (opts : Wire.t) = Wire.map_get_string opts name

let map_entries = function
  | Wire.Map kvs -> kvs
  | _ -> []

let list_items = function
  | Wire.Array xs | Wire.List xs | Wire.Set xs -> xs
  | _ -> []

(* cljs insert_block target resolution:
   before -> left sibling (sibling insert), else parent
   sibling -> block itself
   start -> first child as sibling, else as first child of block
   default/end -> last child as sibling, else as child of block *)
let sibling_of repo uuid dir =
  let* w =
    Runtime.invoke3 "thread-api/get-block-sibling"
      (Wire.String repo)
      (Wire.Array [ Wire.kw "block/uuid"; Wire.Uuid uuid ])
      (Wire.Keyword dir)
  in
  Js.Promise.resolve (block_uuid_of w)

let parent_of repo uuid =
  let* w =
    Runtime.invoke2 "thread-api/get-block-parent"
      (Wire.String repo)
      (Wire.Uuid uuid)
  in
  Js.Promise.resolve (block_uuid_of w)

let children_of repo uuid =
  let* w =
    Runtime.invoke2 "thread-api/get-block-immediate-children"
      (Wire.String repo)
      (Wire.Uuid uuid)
  in
  Js.Promise.resolve (list_items w)

let resolve_target repo block_uuid opts =
  let sibling = opt_bool "sibling" opts in
  let before = opt_bool "before" opts in
  let start = opt_bool "start" opts in
  if before then
    let* left = sibling_of repo block_uuid "left" in
    match left with
    | Some u -> Js.Promise.resolve (u, true)
    | None ->
        let* p = parent_of repo block_uuid in
        Js.Promise.resolve
          (Option.value p ~default:block_uuid, p = None)
  else if sibling then Js.Promise.resolve (block_uuid, true)
  else if start then
    let* cs = children_of repo block_uuid in
    match List.filter_map block_uuid_of cs with
    | first :: _ -> Js.Promise.resolve (first, true)
    | [] -> Js.Promise.resolve (block_uuid, false)
  else
    let* cs = children_of repo block_uuid in
    match List.rev (List.filter_map block_uuid_of cs) with
    | last :: _ -> Js.Promise.resolve (last, true)
    | [] -> Js.Promise.resolve (block_uuid, false)

(* properties arg {name: value} -> list of (raw-key, ident, wire value) *)
let properties_of (props : Wire.t) =
  map_entries props
  |> List.filter_map (fun (k, v) ->
         match k with
         | Wire.String s -> Some (s, property_ident s, v)
         | Wire.Keyword s -> Some (s, property_ident s, v)

         | _ -> None)

(* ---------- cljs api/block.cljs set-block-properties! ----------


   per key: ident via plugin ns; type = existing | schema.type | infer;
   cardinality = existing | (schema.cardinality == "many" || sequential
   value) && schema.cardinality <> "one" -> many; new prop -> upsert;
   json+non-string -> JSON.stringify; string+non-string -> str; seq ->
   one set-block-property per element. *)

(* db-property-type/url? — scheme:`...` per js/URL (any protocol) *)
let url_like s =
  match String.index_opt s ':' with
  | Some i when i > 0 ->
      String.for_all
        (fun c ->
          (c >= 'a' && c <= 'z')
          || (c >= 'A' && c <= 'Z')
          || (c >= '0' && c <= '9')
          || c = '+' || c = '-' || c = '.')
        (String.sub s 0 i)
      && (s.[0] >= 'a' && s.[0] <= 'z' || s.[0] >= 'A' && s.[0] <= 'Z')
  | _ -> false

let is_num = function
  | Wire.Int _ | Wire.Int64 _ | Wire.Float _ -> true
  | _ -> false

let is_url_wire = function Wire.String s -> url_like s | _ -> false

let infer_property_type (v : Wire.t) =
  match v with
  | Wire.Bool _ -> "checkbox"
  | _ when is_num v -> "number"
  | Wire.Array xs | Wire.List xs | Wire.Set xs ->
      if List.for_all is_num xs then "number"
      else if List.for_all is_url_wire xs then "url"
      else "default"
  | Wire.String s -> if url_like s then "url" else "default"
  | Wire.Map _ -> "json"
  | _ -> "default"

(* per-key schema hint: {type, cardinality} map; a bare string schema
   (cljs (:type "page") = nil) carries no hints *)
let schema_for schema key =
  match Wire.get schema key with
  | Some (Wire.Map _ as m) -> m
  | _ -> Wire.Map []

let schema_str name (s : Wire.t) = Wire.map_get_string s name

let kw_of v =
  match v with Wire.Keyword s -> Some s | _ -> None

let existing_type p =
  Option.bind (Wire.get p "logseq.property/type") kw_of

let existing_card p = Option.bind (Wire.get p "db/cardinality") kw_of

let is_seq_wire = function
  | Wire.Array _ | Wire.List _ | Wire.Set _ -> true
  | _ -> false

let stringify_wire (v : Wire.t) =
  Wire.String (Sdk_convert.wire_to_string v)

let str_wire (v : Wire.t) =
  Wire.String
    (match v with
     | Wire.String s -> s
     | Wire.Bool b -> if b then "true" else "false"
     | Wire.Int n -> string_of_int n
     | Wire.Int64 n -> Int64.to_string n
     | Wire.Float f -> string_of_float f
     | other -> Sdk_convert.wire_to_string other)

let property_name_of_ident ident =
  match String.rindex_opt ident '/' with
  | Some i -> String.sub ident (i + 1) (String.length ident - i - 1)
  | None -> ident

(* ops for one (key, ident, value, schema-entry, existing-prop) — cljs
   set-block-properties! per-entry logic *)
let entry_ops ~reset block_uuid (key, ident, v) schema_entry
    (prop : Wire.t option) =
  let existing_t, existing_c =
    match prop with
    | Some p -> (existing_type p, existing_card p)
    | None -> (None, None)
  in
  let schema_type = schema_str "type" schema_entry in
  let schema_card = schema_str "cardinality" schema_entry in
  let ptype =
    match existing_t, schema_type with
    | Some t, _ -> t
    | None, Some t -> t
    | None, None -> (
        match prop with
        | Some _ -> "default"
        | None -> infer_property_type v)
  in
  let many =
    match existing_c with
    | Some c -> c = "db.cardinality/many"
    | None ->
        (schema_card = Some "many" || is_seq_wire v)
        && schema_card <> Some "one"
  in
  if many && ptype = "json" then
    Js.Exn.raiseError "json type doesn't support multiple values";
  (match prop, Wire.get schema_entry "type", Wire.get schema_entry "cardinality" with
   | Some _, Some _, _ | Some _, _, Some _ ->
       Js.Exn.raiseError
         "Use `upsert_property` to modify existing property's schema"
   | _ -> ());
  let values =
    match v with
    | Wire.Array xs | Wire.List xs | Wire.Set xs -> xs
    | other -> [ other ]
  in
  let convert e =
    match ptype, e with
    | "json", Wire.String _ -> e
    | "json", _ -> stringify_wire e
    | "string", Wire.String _ -> e
    | "string", _ -> str_wire e
    | _ -> e
  in
  (match prop with
   | None ->
       [ Wire.Array
           [ Wire.Keyword "upsert-property"
           ; Wire.Array
               [ Wire.Keyword ident
               ; Wire.Map
                   [ (Wire.kw "logseq.property/type", Wire.kw ptype)
                   ; ( Wire.kw "db/cardinality"
                     , Wire.kw
                         (if many then "db.cardinality/many"
                          else "db.cardinality/one") )
                   ]
               ; Wire.Map
                   [ (Wire.kw "property-name", Wire.String key) ]
               ]
           ]
       ]
   | Some _ -> [])
  @ (match prop with
     | Some _ when (many && reset) || v = Wire.Nil ->
         [ Wire.Array
             [ Wire.Keyword "remove-block-property"
             ; Wire.Array [ Wire.Uuid block_uuid; Wire.Keyword ident ]
             ]
         ]
     | _ -> [])
  @ List.map
      (fun e ->
        Wire.Array
          [ Wire.Keyword "set-block-property"
          ; Wire.Array [ Wire.Uuid block_uuid; Wire.Keyword ident; convert e ]
          ])
      values

(* fetch existing property entities for the given idents, then build
   the outliner ops (upsert + remove + set) in order *)
let block_property_ops ?(origin_repo = repo ()) ?(reset = false) block_uuid props schema =
  let idents = List.map (fun (_, i, _) -> Wire.Keyword i) props in
  let* existing = get_many_for_repo origin_repo idents in
  let schema = match schema with Wire.Map _ -> schema | _ -> Wire.Map [] in
  let ops =
    List.concat_map
      (fun ((key, ident, v), prop) ->
        entry_ops ~reset block_uuid (key, ident, v)
          (schema_for schema key) prop)
      (List.combine props existing)
  in
  Js.Promise.resolve ops

(* apply block properties for a known block uuid *)
let save_block_properties ~origin_repo ?(reset = false) block_uuid props schema =
  match props with
  | [] -> Js.Promise.resolve ()
  | _ ->
      let* ops = block_property_ops ~origin_repo ~reset block_uuid props schema in
      let* _ = apply_ops_for_repo ~origin:Sdk origin_repo ops (Wire.Map []) in
      Js.Promise.resolve ()

(* cljs wrap-parse-block: extract refs/tags from the title before
   insert — see Title_refs *)
let parsed_block_map content custom_uuid =
  let* p = Title_refs.parse content in
  Js.Promise.resolve
    (Wire.Map
       ([ ( Wire.String "block/title"
          , Wire.String p.Title_refs.title )
        ; ( Wire.String "block/uuid"
          , Wire.Uuid
              (match custom_uuid with
               | Some u -> u
               | None -> Ui_services.env_random_uuid ()) )
        ]
       @ Title_refs.kvs_of_parsed p))

let insert_block a b c _d =
  match arg_string b with
  | Some content -> (
      let opts = arg_map c in
      let custom_uuid =
        match opt_string "customUUID" opts with
        | Some u -> Some u
        | None -> (
            match Wire.get opts "properties" with
            | Some p -> (
                match Wire.get p "id" with
                | Some (Wire.String u) when Wire.is_uuid_string u -> Some u
                | _ -> None)
            | None -> None)
      in
      let props =
        match Wire.get opts "properties" with
        | Some p -> properties_of p
        | None -> []
      in
      let schema =
        match Wire.get opts "schema" with
        | Some s -> s
        | None -> Wire.Map []
      in
      (let* block = get_entity_json a in
      match block_uuid_of block with
      | None -> resolved_nil
      | Some uuid ->
          let* (target, sibling) = resolve_target (repo ()) uuid opts in
          let* new_block = parsed_block_map content custom_uuid in
          let new_uuid =
            match custom_uuid with
            | Some u -> u
            | None ->
                Option.value
                  ~default:"" (block_uuid_of new_block)
          in
          let insert_opts =
            Wire.Map
              [ (Wire.kw "sibling?", Wire.Bool sibling)
              ; (Wire.kw "keep-uuid?", Wire.Bool true)
              ; ( Wire.kw "ordered-list?"
                , Wire.Bool (Wire.get opts "autoOrderedList" <> Some (Wire.Bool false)))
              ; ( Wire.kw "outliner-op"
                , Wire.Keyword "insert-blocks" )
              ]
          in
          let* prop_ops = block_property_ops new_uuid props schema in
          let* _ =
            apply_ops
              (Wire.Array
                 [ Wire.Keyword "insert-blocks"
                 ; Wire.Array
                     [ Wire.Array [ new_block ]
                     ; Wire.Uuid target
                     ; insert_opts
                     ]
                 ]
              :: prop_ops)
              (Wire.Map [])
          in
          let* w = get_entity new_uuid in
          resolved_result w))
  | _ -> resolved_nil

(* batch blocks [{content, uuid?, properties?, children?}] -> flat
   (uuid, block-map, props) list in pre-order — cljs tree-vec-flatten plus
   the :uuid prewalk in insert-batch-blocks; each node becomes
   {block/title, block/uuid, block/level} and its properties are applied
   afterwards via set-block-property ops (as cljs does) *)
let rec flatten_batch level parent_uuid acc (w : Wire.t) =
  match w with
  | Wire.Map _ ->
      let content =
        match Wire.get w "content" with
        | Some (Wire.String s) -> s
        | _ -> ""
      in
      let uuid =
        match Wire.get w "uuid" with
        | Some (Wire.Uuid u | Wire.String u) when Wire.is_canonical_uuid_string u ->
            String.lowercase_ascii u
        | None | Some Wire.Nil -> Ui_services.env_random_uuid ()
        | Some _ -> invalid_arg "Invalid UUID in batch block"
      in
      let props =
        match Wire.get w "properties" with
        | Some p -> properties_of p
        | None -> []
      in
      (* title parsing is deferred — flats carry the raw content and
         parse_flats rewrites it to id-ref form + block/refs,block/tags *)
      let acc = (uuid, content, level, parent_uuid, props) :: acc in
      (match Wire.get w "children" with
       | Some c ->
           List.fold_left
             (flatten_batch (level + 1) (Some uuid))
             acc (list_items c)
       | None -> acc)
  | _ -> acc

(* cljs with-parent-and-order: children carry :block/parent as a
   [:block/uuid u] lookup-ref — the worker re-derives level from it *)
let flat_map_of uuid level parent_uuid (p : Title_refs.parsed) =
  let parent_kv =
    match parent_uuid with
    | Some pu ->
        [ ( Wire.String "block/parent"
          , Wire.Array [ Wire.kw "block/uuid"; Wire.Uuid pu ] ) ]
    | None -> []
  in
  Wire.Map
    ([ (Wire.String "block/title", Wire.String p.title)
     ; (Wire.String "block/uuid", Wire.Uuid uuid)
     ; (Wire.String "block/level", Wire.Int level) ]
    @ Title_refs.kvs_of_parsed p @ parent_kv)

let parse_flats flats =
  let* a =
    flats
    |> List.map (fun (uuid, content, level, parent, props) ->
           let* p = Title_refs.parse content in
           Js.Promise.resolve
             (uuid, flat_map_of uuid level parent p, props))
    |> Array.of_list |> Js.Promise.all
  in
  Js.Promise.resolve (Array.to_list a)

let insert_batch_block a b c _d =
  match arg_string a with
  | None -> resolved_nil
  | Some id ->
      let opts = arg_map c in
      (let* target = get_entity id in
      match block_uuid_of target with
      | None -> resolved_nil
      | Some uuid ->
          let flats =
            List.rev (List.fold_left (flatten_batch 1 None) [] (list_items (arg_wire b)))
          in
          let* flats = parse_flats flats in
          (* cljs insert-batch-blocks: a page target forces sibling?
             false — children of the page *)
          let is_page = Wire.get target "block/name" <> None in
          let* uuid, sibling =
            if opt_bool "before" opts && not is_page then
              resolve_target (repo ()) uuid opts
            else Js.Promise.resolve (uuid, opt_bool "sibling" opts && not is_page)
          in
          let insert_opts =
            Wire.Map
              [ (Wire.kw "sibling?", Wire.Bool sibling)
              ; (Wire.kw "keep-uuid?", Wire.Bool true)
              ; (Wire.kw "outliner-op", Wire.Keyword "paste")
              ; (Wire.kw "outliner-real-op", Wire.Keyword "insert-block-tree")
              ; (Wire.kw "replace-empty-target?", Wire.Bool false)
              ]
          in
          let schema =
            match Wire.get opts "schema" with
            | Some s -> s
            | None -> Wire.Map []
          in
          let all_idents =
            List.concat_map
              (fun (_, _, props) ->
                List.map (fun (_, i, _) -> Wire.Keyword i) props)
              flats
          in
          let* existing = get_many all_idents in
          (* existing aligns with all_idents order; carve it
                    back per node *)
          let pool = ref existing in
          let prop_ops =
            List.concat_map
              (fun (u, _, props) ->
                let n = List.length props in
                let mine = List.filteri (fun i _ -> i < n) !pool in
                pool := List.filteri (fun i _ -> i >= n) !pool;
                List.concat_map
                  (fun ((key, ident, v), prop) ->
                    entry_ops ~reset:false u (key, ident, v)
                      (schema_for schema key) prop)
                  (List.combine props mine))
              flats
          in
          let* _ =
            apply_ops
              (Wire.Array
                 [ Wire.Keyword "insert-blocks"
                 ; Wire.Array
                     [ Wire.Array
                         (List.map (fun (_, m, _) -> m) flats)
                     ; Wire.Uuid uuid
                     ; insert_opts
                     ]
                 ]
              :: prop_ops)
              (Wire.Map [])
          in
          let* w =
            Runtime.invoke2 "thread-api/get-blocks"
              (Wire.String (repo ()))
              (Wire.Array
                 (List.map
                    (fun (u, _, _) ->
                      Wire.Map
                        [ (Wire.String "id", Wire.String u)
                        ; (Wire.String "opts", Wire.Map [])
                        ])
                    flats))
          in
          let blocks =
            List.filter_map
              Wire.block_of_pair
              (Wire.elems w)
          in
          resolved
            (Js.Json.array
               (Array.of_list
                  (List.map (fun w -> Sdk_json.to_js (Sdk_convert.json_of_wire w))
                     blocks))))

let append_block_in_page a b c _d =
  (* overloads: (content) | (page, content) | (page, content, opts) *)
  let page_arg, content, opts =
    match arg_string b with
    | Some content -> (arg_string a, content, arg_map c)
    | None ->
        (None, Option.value ~default:"" (arg_string a), arg_map b)
  in
  (* cljs <get-current-page-or-today: current page, else today's journal *)
  let target_id =
    match page_arg with
    | Some p -> Js.Promise.resolve p
    | None -> (
        match (Runtime.model ()).Model.route_page with
        | Some p ->
            Js.Promise.resolve
              (Option.value ~default:"" p.Model.page_uuid)
        | None ->
            let r = Option.value ~default:"" (Runtime.model ()).Model.repo in
            let* page_w =
              Runtime.invoke2 "thread-api/get-journal-page-by-day"
                (Wire.String r)
                (Wire.Int (Dates.today_journal_day ()))
            in
            Js.Promise.resolve
              (Option.value ~default:""
                 (Wire.map_get_uuid page_w "block/uuid")))
  in
  let opts' =
    match opts with
    | Wire.Map kvs -> Wire.Map ((Wire.String "sibling", Wire.Bool false) :: kvs)
    | _ -> opts
  in
  let* target_id = target_id in
  (* cljs append-block-in-page creates a missing named page first *)
  let* e = get_entity target_id in
  let* () =
    match e, Wire.is_uuid_string target_id, target_id with
    | Wire.Nil, false, name when name <> "" ->
        let* _ =
          apply_op "create-page"
            [ Wire.String name; Wire.Map [] ]
        in
        Js.Promise.resolve ()
    | _ -> Js.Promise.resolve ()
  in
  insert_block (Js.Json.string target_id)
    (Js.Json.string content)
    (Sdk_json.to_js (Sdk_convert.json_of_wire opts'))
    Js.Json.null

let update_block a b c _d =
  match arg_string b with
  | Some content ->
      let opts = arg_map c in
      let origin_repo = repo () in
      (let* block = get_entity_json_for_repo origin_repo a in
      match block_uuid_of block with
      | None -> resolved_nil
      | Some uuid ->
          let props =
            match Wire.get opts "properties" with
            | Some p -> properties_of p
            | None -> []
          in
          let schema =
            match Wire.get opts "schema" with
            | Some s -> s
            | None -> Wire.Map []
          in
          (* cljs update-block applies properties BEFORE save-block *)
          let* () =
            save_block_properties ~origin_repo
              ~reset:(opt_bool "resetPropertyValues" opts
                      || opt_bool "reset-property-values" opts
                      || opt_bool "reset" opts)
              uuid props schema
          in
          (* cljs updateBlock -> save-block! -> wrap-parse-block *)
          let* p = Title_refs.parse ~origin_repo content in
          let* _ =
            apply_op_for_repo ~origin:Sdk origin_repo "save-block"
              [ Wire.Map
                  ([ ( Wire.String "block/uuid"
                     , Wire.Uuid uuid )
                   ; ( Wire.String "block/title"
                     , Wire.String p.Title_refs.title )
                   ]
                  @ Title_refs.kvs_of_parsed p)
              ; Wire.Map []
              ]
          in
          resolved_nil)
  | _ -> resolved_nil

let remove_block a _b _c _d =
  let* block = get_entity_json a in
  match block_uuid_of block with
  | None -> resolved_nil
  | Some uuid ->
      let* _ =
        apply_op "delete-blocks"
          [ Wire.Array [ Wire.Uuid uuid ]; Wire.Map [] ]
      in
      resolved_nil

(* cljs create-page: create (or reuse) the page, then run its
   properties through db-based-save-block-properties! with opts.schema *)
let create_page_with_flags ~origin_repo name journal class_ uuid custom_uuid props schema =
  let opts =
    [ (Wire.kw "journal?", Wire.Bool journal)
    ; (Wire.kw "class?", Wire.Bool class_)
    ; ( Wire.kw "uuid"
      , Wire.Uuid (match custom_uuid with Some u -> u | None -> uuid) )
    ; (* cljs <create! defaults :split-namespace? true — "Foo/Bar"
         creates the namespace parents instead of failing validation *)
      (Wire.kw "split-namespace?", Wire.Bool true)
    ]

  in
  let* r = apply_op_for_repo ~origin:Sdk origin_repo "create-page" [ Wire.String name; Wire.Map opts ] in
  let* u =
    Js.Promise.resolve
      (match Wire.elems r with
       | [ _; Wire.Uuid u ] -> u
       | [ _; Wire.String u ] -> u
       | _ -> uuid)
  in
  let* page = get_entity_for_repo origin_repo u in
  let* () =
    match block_uuid_of page with
    | Some puuid ->
        save_block_properties ~origin_repo puuid props schema
    | None -> Js.Promise.resolve ()
  in
  (* journals get a worker-assigned day uuid — resolve the
            entity under u, not the caller's uuid *)
  let* w = get_entity_for_repo origin_repo u in
  resolved_result w


let create_page a b c _d =
  match arg_string a with
  | None -> resolved_nil
  | Some name ->
      let opts = arg_map c in
      let uuid =
        match opt_string "customUUID" opts with
        | Some u -> u
        | None -> Ui_services.env_random_uuid ()
      in
      (* properties live in arg b — cljs create_page(name, properties, opts) *)
      let props = properties_of (arg_map b) in
      let schema =
        match Wire.get opts "schema" with
        | Some s -> s
        | None -> Wire.Map []
      in
      let origin_repo = repo () in
      let* existing = get_entity_for_repo origin_repo name in
      let* res =
        match existing with
        | Wire.Nil ->
            create_page_with_flags ~origin_repo name (opt_bool "journal" opts)
              (opt_bool "class" opts) uuid
              (opt_string "customUUID" opts) props schema
        | _ -> resolved_result existing
      in
      (* cljs create-page ends in redirect-to-page! — navigating to the
         created/existing page, which is also what pushes it into
         recent-pages *)
      let* e = get_entity_for_repo origin_repo name in
      (match block_uuid_of e with
       | Some u when repo () = origin_repo ->
           Runtime.mark_nav ();
           Ui_services.nav_set_hash (Runtime.nav_hash ("#/page/" ^ u))
       | _ -> ());
      Js.Promise.resolve res

(* Date-only strings retain their calendar day; other inputs use the
   local day of the parsed instant. Journal pages get a day-derived
   uuid worker-side (Common_uuid/gen_journal_page_uuid), so resolve
   the entity by its formatted title, not a client-generated uuid *)
let create_journal_page a _b _c _d =
  let day_int =
    match Js.Json.classify a with
    | Js.Json.JSONNumber ms ->
        Some (Dates.journal_day_of (Dates.of_ms ms))
    | Js.Json.JSONString s -> (
        match float_of_string_opt s with
        | Some ms -> Some (Dates.journal_day_of (Dates.of_ms ms))
        | None
          when String.length s = 10 && s.[4] = '-' && s.[7] = '-' ->
            Option.bind (Dates.parse_local_datetime s) (fun date ->
              let f = Dates.fields date in
              if Printf.sprintf "%04d-%02d-%02d" f.year f.month f.day = s then
                Some (Dates.journal_day_of date)
              else None)
        | None ->
            Option.map Dates.journal_day_of (Dates.parse s))
    | _ -> None
  in
  match day_int with
  | None -> resolved_nil
  | Some day ->
      let y, m, d = day / 10000, day mod 10000 / 100, day mod 100 in
      create_page_with_flags ~origin_repo:(repo ())
        (Printf.sprintf "%04d-%02d-%02d" y m d)
        true false
        (Ui_services.env_random_uuid ())
        None [] (Wire.Map [])

(* schema remap — cljs upsert-property-aux: type→logseq.property/type
   keyword, cardinality→db/cardinality kw, hide→logseq.property/hide?,
   public→public?; type restricted to the known set *)
let valid_property_types =
  [ "default"; "number"; "date"; "datetime"; "checkbox"; "url"; "node"
  ; "asset"; "json"; "string" ]

let schema_entry (k, v) =
  let ks = match k with Wire.String s | Wire.Keyword s -> s | _ -> "" in
  match ks with
  | "type" -> (
      match v with
      | Wire.String s when List.mem s valid_property_types ->
          Some (Wire.kw "logseq.property/type", Wire.kw s)
      | Wire.Keyword s when List.mem s valid_property_types ->
          Some (Wire.kw "logseq.property/type", Wire.kw s)
      | _ -> Some (Wire.kw "logseq.property/type", Wire.kw "default"))
  | "cardinality" -> (
      match v with
      | Wire.String "many" | Wire.Keyword "many" | Wire.Keyword "db.cardinality/many"
      | Wire.String "db.cardinality/many" ->
          Some (Wire.kw "db/cardinality", Wire.kw "db.cardinality/many")
      | _ -> Some (Wire.kw "db/cardinality", Wire.kw "db.cardinality/one"))
  | "hide" -> Some (Wire.kw "logseq.property/hide?", v)
  | "public" -> Some (Wire.kw "public?", v)
  | _ -> Some (Wire.Keyword ks, v)

let upsert_property_op name ident schema_wire =
  (* upsert-property op for a tagProperty entry: schema has cljs keys
     (type/cardinality/hide/public) -> wire schema map *)
  let entries = map_entries schema_wire in
  let schema' =
    Wire.Map (List.filter_map schema_entry entries)
  in
  Wire.Array
    [ Wire.Keyword "upsert-property"
    ; Wire.Array
        [ Wire.Keyword ident
        ; schema'
        ; Wire.Map [ (Wire.kw "property-name", Wire.String name) ]
        ]
    ]

(* upsert each tagProperty unless it already exists *)
let upsert_tag_properties idents =
  let* existing = get_many (List.map (fun (_, i, _) -> Wire.Keyword i) idents) in
  let upserts =
    List.filter_map
      (fun ((name, ident, tp), ex) ->
        match ex with
        | Some _ -> None
        | None ->
            Some
              (upsert_property_op name ident
                 (match Wire.get tp "schema" with
                  | Some s -> s
                  | None -> Wire.Map [])))
      (List.combine idents existing)
  in
  match upserts with
  | [] -> Js.Promise.resolve ()
  | _ ->
      let* _ = apply_ops upserts (Wire.Map []) in
      Js.Promise.resolve ()

(* link tagProperties via :logseq.property.class/properties [db-ids] *)
let link_tag_properties uuid idents =
  let* ps = get_many (List.map (fun (_, i, _) -> Wire.Keyword i) idents) in
  let ids =
    List.filter_map
      (fun p ->
        match p with
        | Some p -> Wire.map_get_int p "db/id"
        | None -> None)
      ps
  in
  let* _ =
    apply_op "set-block-property"
      [ Wire.Uuid uuid
      ; Wire.Keyword "logseq.property.class/properties"
      ; Wire.Array (List.map (fun i -> Wire.Int i) ids)
      ]
  in
  Js.Promise.resolve ()

(* cljs create-tag: <create-class! title {:class-ident-namespace
   plugin-ns} then tagProperties each upsert-property-aux'd and linked
   via :logseq.property.class/properties [db-ids] *)
let create_tag a b _c _d =
  match arg_string a with
  | None -> resolved_nil
  | Some title ->
      let uuid = Ui_services.env_random_uuid () in
      let opts = arg_map b in
      let idents =
        match Wire.get opts "tagProperties" with
        | Some (Wire.Array xs) | Some (Wire.List xs) ->
            List.filter_map
              (fun tp ->
                match Wire.map_get_string tp "name" with
                | Some n -> Some (n, property_ident n, tp)
                | None -> None)
              xs
        | _ -> []
      in
      let* _ =
        apply_op "create-page"
          [ Wire.String title
          ; Wire.Map
              [ (Wire.kw "class?", Wire.Bool true)
              ; (Wire.kw "uuid", Wire.Uuid uuid)
              ; ( Wire.kw "class-ident-namespace"
                , Wire.kw "plugin.class._test_plugin" )
              ]
          ]
      in
      let* () = upsert_tag_properties idents in
      let* () =
        match idents with
        | [] -> Js.Promise.resolve ()
        | _ -> link_tag_properties uuid idents
      in
      let* w = get_entity uuid in
      resolved_result w

let delete_page a _b _c _d =
  let* page = get_entity_json a in
  match block_uuid_of page with
  | None -> resolved_nil
  | Some uuid ->
      let* _ = apply_op "delete-page" [ Wire.Uuid uuid; Wire.Map [] ] in
      resolved_nil

let upsert_block_property a b c d =
  match arg_string b with
  | Some key -> (
      let opts = arg_map d in
      let origin_repo = repo () in
      (let* block = get_entity_json_for_repo origin_repo a in
      match block_uuid_of block with
      | None -> resolved_nil
      | Some uuid ->
          (* cljs upsert-block-property → db-based-save-block-properties!
             with {key schema} *)
          let schema =
            match Wire.get opts "schema" with
            | Some s -> Wire.Map [ (Wire.String key, s) ]
            | None -> Wire.Map []
          in
          let* () =
            save_block_properties ~origin_repo
              ~reset:(opt_bool "reset" opts
                      || opt_bool "resetPropertyValues" opts)
              uuid [ (key, property_ident key, arg_wire c) ] schema
          in
          resolved_nil))
  | _ -> resolved_nil

let remove_block_property a b _c _d =
  match arg_string b with
  | Some key -> (
      let ident = property_ident key in
      (let* block = get_entity_json a in
      match block_uuid_of block with
      | None -> resolved_nil
      | Some uuid ->
          let* _ =
            apply_op "remove-block-property"
              [ Wire.Uuid uuid; Wire.Keyword ident ]
          in
          let* prop = get_entity_ident ident in
          (* the broadcast refresh is debounced;
                    drop the rendered row so the DOM is
                    settled when this promise resolves *)
          (match
             Wire.map_get_string prop "block/title"
           with
           | Some t ->
               Properties_area.drop_row
                 ~owner_uuid:uuid ~title:t
           | None -> ());
          resolved_nil))
  | _ -> resolved_nil


let upsert_property a b c _d =
  match arg_string a with
  | None -> resolved_nil
  | Some name ->
      let ident = property_ident name in
      let entries = map_entries (arg_wire b) in
      let has_type =
        List.exists
          (fun (k, _) ->
            match k with
            | Wire.String "type" | Wire.Keyword "type" -> true
            | _ -> false)
          entries
      in
      let schema' =
        Wire.Map
          ((if has_type then []
            else [ (Wire.kw "logseq.property/type", Wire.kw "default") ])
           @ List.filter_map schema_entry entries)
      in
      let opts =
        Wire.Map
          ( (Wire.kw "property-name"
            , Wire.String (sanitize_property_name name))
          :: (match arg_map c with
              | Wire.Map kvs -> kvs
              | _ -> []) )
      in
      (let* w = apply_op "upsert-property" [ Wire.Keyword ident; schema'; opts ] in
      match w with
      | Wire.Map _ -> resolved_result w
      | _ ->
          let* p = get_entity_ident ident in
          resolved_wire p)

let remove_property a _b _c _d =
  match arg_string a with
  | None -> resolved_nil
  | Some name ->
      (let* p = get_entity_ident (property_ident name) in
      match block_uuid_of p with
      | None -> resolved_nil
      | Some uuid ->
          let* _ = apply_op "delete-page" [ Wire.Uuid uuid; Wire.Map [] ] in
          resolved_nil)

(* cljs add-tag-extends passes (:db/id tag) (:db/id extend); the
   set-block-property op's SBlockId arg accepts uuids only *)

(* entity/property? — logseq.property/type marks a property node *)
let is_property_entity (w : Wire.t) =
  Wire.get w "logseq.property/type" <> None

let db_ident_of (w : Wire.t) =
  match Wire.get w "db/ident" with
  | Some (Wire.Keyword s) | Some (Wire.String s) -> Some s
  | _ -> None

(* cljs ldb/built-in? *)
let built_in (w : Wire.t) =
  match Wire.get w "logseq.property/built-in?" with
  | Some (Wire.Bool b) -> b
  | _ -> false

(* cljs throw-error-if-not-tag!: "Not a tag: <raw arg>" *)
let not_a_tag j =
  Js.Promise.reject
    (Failure
       ("Not a tag: "
       ^ (match arg_string j with
          | Some s -> s
          | None -> Js.Json.stringify j)))

(* cljs add-tag-extends: class? on both sides, built-in tags' extends
   are frozen *)
let add_tag_extends a b _c _d =
  let* (tag, ext) = Js.Promise.all2 (get_entity_json a, get_entity_json b) in
  if not (is_class_entity tag) then not_a_tag a
  else if not (is_class_entity ext) then not_a_tag b
  else if built_in tag then
    Js.Promise.reject (Failure "Built-in tag's extends can't be modified")
  else
    match block_uuid_of tag, Wire.map_get_int ext "db/id" with
    | Some t, Some e ->
        let* _ =
          apply_op "set-block-property"
            [ Wire.Uuid t
            ; Wire.Keyword "logseq.property.class/extends"
            ; Wire.Int e
            ]
        in
        resolved_nil
    | _ -> resolved_nil

(* cljs remove-tag-extends: same validation, delete-property-value! *)
let remove_tag_extends a b _c _d =
  let* (tag, ext) = Js.Promise.all2 (get_entity_json a, get_entity_json b) in
  if not (is_class_entity tag) then not_a_tag a
  else if not (is_class_entity ext) then not_a_tag b
  else if built_in tag then
    Js.Promise.reject (Failure "Built-in tag's extends can't be modified")
  else
    match block_uuid_of tag, Wire.map_get_int ext "db/id" with
    | Some t, Some e ->
        let* _ =
          apply_op "delete-property-value"
            [ Wire.Uuid t
            ; Wire.Keyword "logseq.property.class/extends"
            ; Wire.Int e
            ]
        in
        resolved_nil
    | _ -> resolved_nil


(* cljs set-property-node-tags: <get-block on the raw property id,
   entity/property? check, then every tag-id must be a number —
   set-block-property! :logseq.property/classes [tag-db-ids...] *)
let set_property_node_tags a b _c _d =
  let* p = get_entity_json a in
  if not (is_property_entity p) then
    Js.Promise.reject (Failure "Not a valid property")
  else
    let items = list_items (arg_wire b) in
    if
      List.exists
        (fun w ->
          match w with
          | Wire.Int _ | Wire.Int64 _ | Wire.Float _ -> false
          | _ -> true)
        items
    then Js.Promise.reject (Failure "Tag id should be a number")
    else
      let tags =
        List.map
          (fun w ->
            match w with
            | Wire.Int n -> Wire.Int n
            | Wire.Int64 n -> Wire.Int (Int64.to_int n)
            | Wire.Float f -> Wire.Int (int_of_float f)
            | other -> other)
          items
      in
      (match block_uuid_of p with
      | None -> resolved_nil
      | Some puuid ->
          let* _ =
            apply_op "set-block-property"
              [ Wire.Uuid puuid
              ; Wire.Keyword "logseq.property/classes"
              ; Wire.Array tags
              ]
          in
          resolved_nil)

(* ---------- cljs api/db-based tag/property + cli-based import -------

   Missing logseq.api surface used by seeding tooling: add-block-tag,
   tag-add-property, add-property-value-choices (db-based.cljs) and
   upsert-nodes / import-edn (db_based/cli.cljs). Same
   apply-outliner-ops path as the rest of this module. *)

(* tag entity via resolve-tag-eid (uuid / ns-ident / db-id /
   plugin-ns name), with a case-page title fallback — cljs does
   <get-block eid then <get-block tag-id *)
let get_tag_entity j =
  let* tag = get_by_id (Sdk_read.resolve_tag_eid j) in
  match tag, arg_string j with
  | Wire.Nil, Some name -> get_entity name
  | _ -> Js.Promise.resolve tag

(* property entity: uuid or qualified ident resolve directly; bare
   names go through the plugin property prefix (property_ident), per
   cljs resolve-property-eid *)
let get_property_entity j =
  match eid_wire_of_json j with
  | Some (Wire.String s) -> (
      let s' = trim_leading s in
      if Wire.is_uuid_string s' then get_by_id (Wire.Uuid s')
      else if String.contains s' '/' then get_by_id (Wire.Keyword s')
      else get_entity_ident (property_ident s'))
  | Some w -> get_by_id w
  | None -> Js.Promise.resolve Wire.Nil

(* cljs (and (built-in? p) (not (public-built-in-property? p))) *)
let private_built_in (w : Wire.t) =
  let flag k =
    match Wire.get w k with Some (Wire.Bool b) -> b | _ -> false
  in
  flag "logseq.property/built-in?" && not (flag "logseq.property/public?")

(* cljs add-block-tag: resolves block + tag, rejects non-class tags,
   then db-page-handler/add-tag — set-block-property! :block/tags with
   the tag's db/id *)
let add_block_tag a b _c _d =
  let* (block, tag) =
    Js.Promise.all2 (get_entity_json a, get_tag_entity b)
  in
  if not (is_class_entity tag) then
    Js.Promise.reject
      (Failure
         ("Not a tag: "
         ^ (match arg_string b with Some s -> s | None -> "")))
  else
    match block_uuid_of block, Wire.map_get_int tag "db/id" with
    | Some uuid, Some tid -> (
        (* cljs db-page-handler/add-tag: save-current-block! then
           <valid-tag?; an invalid pair shows the worker's notification
           payload instead of tagging *)
        (match Editor_state.editing_uuid () with
         | Some u -> Editor_actions.save_if_dirty u
         | None -> ());
        let block_id =
          match Wire.map_get_int block "db/id" with
          | Some n -> Wire.Int n
          | None -> Wire.Uuid uuid
        in
        let* v =
          Runtime.invoke3 "thread-api/validate-block-tag"
            (Wire.String (repo ()))
            block_id (Wire.Int tid)
        in
        match Wire.get v "valid?" with
        | Some (Wire.Bool true) ->
            let* _ =
              apply_op "set-block-property"
                [ Wire.Uuid uuid; Wire.Keyword "block/tags"; Wire.Int tid ]
            in
            resolved_nil
        | _ ->
            let payload =
              match Wire.get v "payload" with
              | Some p -> p
              | None -> Wire.Map []
            in
            let msg = Option.value ~default:"" (Wire.map_get_string payload "message") in
            let ty = Option.value ~default:"error" (Wire.map_get_string payload "type") in
            ignore
              (Sdk_ui.show_msg (Js.Json.string msg) (Js.Json.string ty)
                 Js.Json.null Js.Json.null);
            resolved_nil)
    | _ -> resolved_nil

(* cljs tag-add-property: class-add-property op after tag/property
   validation; private built-ins are rejected *)
let add_tag_property a b _c _d =
  let* (tag, property) =
    Js.Promise.all2 (get_tag_entity a, get_property_entity b)
  in
  if not (is_class_entity tag) then
    Js.Promise.reject (Failure "Not a valid tag")
  else if not (is_property_entity property) then
    Js.Promise.reject (Failure "Not a valid property")
  else if private_built_in property then
    Js.Promise.reject
      (Failure "This is a private built-in property that can't be used.")
  else
    match block_uuid_of tag, db_ident_of property with
    | Some uuid, Some ident ->
        let* _ =
          apply_op "class-add-property"
            [ Wire.Uuid uuid; Wire.Keyword ident ]
        in
        (* cljs returns the re-fetched tag entity *)
        let* tag' = get_by_id (Wire.Uuid uuid) in
        resolved_result tag'
    | _ -> resolved_nil

(* cljs add-property-value-choices: property ident + choice uuids ->
   add-existing-values-to-closed-values! *)
let add_property_value_choices a b _c _d =
  let* property = get_property_entity a in
  if not (is_property_entity property) then
    Js.Promise.reject (Failure "Not a valid property")
  else
    match db_ident_of property with
    | None -> resolved_nil
    | Some ident ->
        let uuids =
          list_items (arg_wire b)
          |> List.filter_map (fun w ->
                 match w with
                 | Wire.Uuid u -> Some u
                 | Wire.Map _ -> Wire.map_get_uuid w "uuid"
                 | Wire.String u when Wire.is_uuid_string u -> Some u
                 | _ -> None)
        in
        let* _ =
          apply_op "add-existing-values-to-closed-values"
            [ Wire.Keyword ident
            ; Wire.Array (List.map (fun u -> Wire.Uuid u) uuids) ]
        in
        resolved_nil

(* cljs summarize-upsert-operations: "Dry run: " prefix +
   "Added: {:page 2, :block 3}. Edited: {...}." with pr-str maps *)
let summarize_upsert_ops ops dry_run =
  let counts_of op_name =
    List.fold_left
      (fun acc o ->
        match
          ( Wire.map_get_string o "operation"
          , Wire.map_get_string o "entityType" )
        with
        | Some op, Some et when op = op_name -> (
            match List.assoc_opt et acc with
            | Some _ ->
                List.map
                  (fun (k, v) -> if k = et then (k, v + 1) else (k, v))
                  acc
            | None -> acc @ [ (et, 1) ])
        | _ -> acc)
      [] ops
  in
  let pr_map counts =
    "{"
    ^ String.concat ", "
        (List.map
           (fun (k, n) -> ":" ^ k ^ " " ^ string_of_int n)
           counts)
    ^ "}"
  in
  (if dry_run then "Dry run: " else "")
  ^ (match counts_of "add" with
     | [] -> ""
     | cs -> "Added: " ^ pr_map cs ^ ".")
  ^ (match counts_of "edit" with
     | [] -> ""
     | cs -> " Edited: " ^ pr_map cs ^ ".")

(* cljs upsert-nodes: build the import EDN in the worker, transact it
   via the batch-import-edn outliner op unless dry-run *)
let upsert_nodes a b _c _d =
  let ops = list_items (arg_wire a) in
  let opts = arg_map b in
  let dry_run = opt_bool "dry-run" opts || opt_bool "dryRun" opts in
  (* capture the target repo before the first await — reading it after an
     async boundary could target a graph the user switched to mid-flight *)
  let origin_repo = repo () in
  let* edn =
    Runtime.invoke2 "thread-api/api-build-upsert-nodes-edn"
      (Wire.String origin_repo)
      (Wire.Array ops)
  in
  let* result =
    if dry_run then Js.Promise.resolve Wire.Nil
    else
      apply_op_for_repo ~origin:Sdk origin_repo "batch-import-edn"
        [ edn; Wire.Map [ (Wire.kw "validate-scope", Wire.Keyword "tx") ] ]
  in
  (match Wire.get result "error" with
   | Some (Wire.String e) -> Js.Promise.reject (Failure e)
   | _ -> resolved (Js.Json.string (summarize_upsert_ops ops dry_run)))

(* cljs import-edn: arg is a transit-encoded export map string *)
let import_edn a _b _c _d =
  match arg_string a with
  | None -> resolved_nil
  | Some s ->
      (match (try Some (Transit.of_string s) with _ -> None) with
       | None -> Js.Promise.reject (Failure "Invalid transit EDN data")
       | Some edn ->
           let* result =
             apply_op "batch-import-edn" [ edn; Wire.Map [] ]
           in
           (match Wire.get result "error" with
            | Some (Wire.String e) -> Js.Promise.reject (Failure e)
            | _ -> resolved_nil))

(* cljs remove-block-tag: same resolution as add-block-tag, then
   delete-property-value! :block/tags (:db/id tag) — no validate call *)
let remove_block_tag a b _c _d =
  let* (block, tag) =
    Js.Promise.all2 (get_entity_json a, get_tag_entity b)
  in
  if not (is_class_entity tag) then not_a_tag b
  else
    match block_uuid_of block, Wire.map_get_int tag "db/id" with
    | Some uuid, Some tid ->
        let* _ =
          apply_op "delete-property-value"
            [ Wire.Uuid uuid; Wire.Keyword "block/tags"; Wire.Int tid ]
        in
        resolved_nil
    | _ -> resolved_nil

(* cljs tag-remove-property: class-remove-property! then re-fetch the
   tag through get-case-page (result->js) *)
let remove_tag_property a b _c _d =
  let* (tag, property) =
    Js.Promise.all2 (get_tag_entity a, get_property_entity b)
  in
  if not (is_class_entity tag) then
    Js.Promise.reject (Failure "Not a valid tag")
  else if not (is_property_entity property) then
    Js.Promise.reject (Failure "Not a valid property")
  else
    match block_uuid_of tag, db_ident_of property with
    | Some uuid, Some ident ->
        let* _ =
          apply_op "class-remove-property"
            [ Wire.Uuid uuid; Wire.Keyword ident ]
        in
        let* tag' = get_by_id (Wire.Uuid uuid) in
        resolved_result tag'
    | _ -> resolved_nil

(* cljs set-block-icon: icon-type whitelist, non-blank name, emoji
   names resolve to their mart id — set-block-property!
   :logseq.property/icon {:type kw :id string} *)
let emoji_id_of_name = Emoji_mart.emoji_id_of_name

let set_block_icon a b c _d =
  let icon_type = Option.value ~default:"" (arg_string b) in
  let icon_name = Option.value ~default:"" (arg_string c) in
  if icon_type <> "tabler-icon" && icon_type <> "emoji" then
    Js.Promise.reject
      (Failure "icon-type should be one of [tabler-icon, emoji]")
  else if String.trim icon_name = "" then
    Js.Promise.reject (Failure "icon-name should be a non-blank string")
  else
    let icon_id =
      if icon_type = "emoji" then emoji_id_of_name icon_name
      else Some icon_name
    in
    match icon_id with
    | None -> Js.Promise.reject (Failure ("Can't find emoji for " ^ icon_name))
    | Some icon_id ->
        let* block = get_entity_json a in
        (match block_uuid_of block with
         | Some uuid ->
             let* _ =
               apply_op "set-block-property"
                 [ Wire.Uuid uuid
                 ; Wire.Keyword "logseq.property/icon"
                 ; Wire.Map
                     [ (Wire.kw "type", Wire.Keyword icon_type)
                     ; (Wire.kw "id", Wire.String icon_id) ]
                 ]
             in
             resolved_nil
         | None -> resolved_nil)

let remove_block_icon a _b _c _d =
  let* block = get_entity_json a in
  match block_uuid_of block with
  | Some uuid ->
      let* _ =
        apply_op "remove-block-property"
          [ Wire.Uuid uuid; Wire.Keyword "logseq.property/icon" ]
      in
      resolved_nil
  | None -> resolved_nil

(* cljs prepend-block-in-page: same page-or-today resolution as
   append-block-in-page, insert at the first child *)
let prepend_block_in_page a b c _d =
  let page_arg, content, opts =
    match arg_string b with
    | Some content -> (arg_string a, content, arg_map c)
    | None -> (None, Option.value ~default:"" (arg_string a), arg_map b)
  in
  let target_id =
    match page_arg with
    | Some p -> Js.Promise.resolve p
    | None -> (
        match (Runtime.model ()).Model.route_page with
        | Some p ->
            Js.Promise.resolve
              (Option.value ~default:"" p.Model.page_uuid)
        | None ->
            let r = Option.value ~default:"" (Runtime.model ()).Model.repo in
            let* page_w =
              Runtime.invoke2 "thread-api/get-journal-page-by-day"
                (Wire.String r)
                (Wire.Int (Dates.today_journal_day ()))
            in
            Js.Promise.resolve
              (Option.value ~default:""
                 (Wire.map_get_uuid page_w "block/uuid")))
  in
  let opts' =
    let forced =
      [ (Wire.String "sibling", Wire.Bool false)
      ; (Wire.String "before", Wire.Bool false)
      ; (Wire.String "start", Wire.Bool true) ]
    in
    match opts with
    | Wire.Map kvs ->
        Wire.Map
          (forced
          @ List.filter
              (fun (k, _) ->
                match k with
                | Wire.String s | Wire.Keyword s ->
                    s <> "sibling" && s <> "before" && s <> "start"
                | _ -> true)
              kvs)
    | _ -> Wire.Map forced
  in
  let* target_id = target_id in
  let* e = get_entity target_id in
  let* () =
    match e, Wire.is_uuid_string target_id, target_id with
    | Wire.Nil, false, name when name <> "" ->
        let* _ =
          apply_op "create-page" [ Wire.String name; Wire.Map [] ]
        in
        Js.Promise.resolve ()
    | _ -> Js.Promise.resolve ()
  in
  insert_block (Js.Json.string target_id) (Js.Json.string content)
    (Sdk_json.to_js (Sdk_convert.json_of_wire opts'))
    Js.Json.null

let move_block a b c _d =
  let* src, tgt = Js.Promise.all2 (get_entity_json a, get_entity_json b) in
  match block_uuid_of src, block_uuid_of tgt with
  | Some src_u, Some tgt_u when src_u <> tgt_u ->
      let opts = arg_map c in
      let move target options =
        let* _ = apply_op "move-blocks"
          [ Wire.Array [ Wire.Uuid src_u ]; Wire.Uuid target; Wire.Map options ]
        in
        resolved_nil
      in
      if opt_bool "before" opts then
        let* left = sibling_of (repo ()) tgt_u "left" in
        (match left with
         | Some uuid when uuid = src_u -> resolved_nil
         | Some uuid -> move uuid [Wire.kw "sibling?", Wire.Bool true]
         | None ->
             let* parent = parent_of (repo ()) tgt_u in
             match parent with
             | Some uuid -> move uuid [Wire.kw "top?", Wire.Bool true]
             | None -> resolved_nil)
      else move tgt_u [Wire.kw "sibling?", Wire.Bool (not (opt_bool "children" opts))]
  | _ -> resolved_nil

(* cljs page-handler/rename!: uuid arg required, returns true *)
let rename_page a b _c _d =
  match arg_string a, arg_string b with
  | Some u, _ when not (Wire.is_uuid_string u) ->
      Js.Promise.reject (Failure "Invalid page uuid")
  | Some u, Some name ->
      let* _ =
        apply_op "rename-page" [ Wire.Uuid u; Wire.String name ]
      in
      resolved (Js.Json.boolean true)
  | _ -> resolved_nil

(* cljs restore-page: page-handler/restore-recycled! on the uuid *)
let restore_page a _b _c _d =
  let* page = get_entity_json a in
  match block_uuid_of page with
  | Some uuid ->
      let* _ = apply_op "restore-recycled" [ Wire.Uuid uuid ] in
      resolved_nil
  | None -> resolved_nil

(* cljs delete-recycled-page-permanently: only recycled pages *)
let delete_recycled_page_permanently a _b _c _d =
  let* page = get_entity_json a in
  let recycled =
    match Wire.get page "logseq.property/deleted-at" with
    | Some (Wire.Int _) | Some (Wire.Int64 _) | Some (Wire.Date_ms _) ->
        true
    | _ -> false
  in
  match recycled, block_uuid_of page with
  | true, Some uuid ->
      let* _ = apply_op "recycle-delete-permanently" [ Wire.Uuid uuid ] in
      resolved_nil
  | _ -> resolved_nil

(* cljs new-block-uuid: a fresh block uuid string *)
let new_block_uuid _a _b _c _d =
  resolved (Js.Json.string (Ui_services.env_random_uuid ()))

(* cljs force-save-graph — no manual save step exists on the web
   runtime; every write already goes through the worker *)
let force_save_graph _a _b _c _d = resolved (Js.Json.boolean true)

(* cljs set-file-content: restricted to the four built-in custom file
   paths; raw file entity tx *)
let set_file_content a b _c _d =
  let valid_paths =
    [ "logseq/custom.js"; "logseq/custom.css"
    ; "logseq/publish.js"; "logseq/publish.css" ]
  in
  match arg_string b, arg_string a with
  | None, _ ->
      Js.Promise.reject (Failure "content should be a string")
  | Some content, Some path ->
      if not (List.mem path valid_paths) then
        Js.Promise.reject (Failure "Invalid path")
      else
        let* _ =
          Runtime.invoke "thread-api/transact"
            [ Wire.String (repo ())
            ; Wire.Array
                [ Wire.Map
                    [ (Wire.kw "file/path", Wire.String path)
                    ; (Wire.kw "file/content", Wire.String content) ] ]
            ; Wire.Nil
            ; Wire.Nil ]
        in
        Custom_css.on_file_saved path content;
        resolved (Js.Json.boolean true)
  | _, _ -> resolved_nil

(* cljs download-graph-db / download-graph-pages reuse the graph
   exporter (sqlite binary / db-only zip) *)
let download_graph_db _a _b _c _d =
  let* () = Exporter.export_binary () in
  resolved_nil

let download_graph_pages _a _b _c _d =
  let* () = Exporter.export_zip () in
  resolved_nil
