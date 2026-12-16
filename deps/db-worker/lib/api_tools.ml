(* logseq.api.db-based/tools.cljs build-upsert-nodes-edn — LLM upsert
   operations -> import EDN (+ validation).

   The malli Upsert-nodes-operations-schema is replaced by explicit
   checks with the same fail-fast semantics. *)

open Datascript


exception Api_error = Dispatcher.Exn_info

let fail_api message data = raise (Dispatcher.Exn_info (message, data))

(* --- wire accessors for the operation maps --- *)

let field (m : Wire.t) (k : string) : Wire.t option = Wire.get k m

let field_str m k =
  match field m k with
  | Some (Wire.String s) -> Some s
  | _ -> None

let field_str_list m k : string list =
  match field m k with
  | Some (Wire.Array xs | Wire.List xs | Wire.Set xs) ->
      List.filter_map (function Wire.String s -> Some s | _ -> None) xs
  | _ -> []

let data_of (op : Wire.t) : Wire.t =
  match field op "data" with
  | Some (Wire.Map _ as d) -> d
  | _ -> Wire.Map []

let data_str op k = field_str (data_of op) k
let data_str_list op k = field_str_list (data_of op) k

let entity_type op = Option.value (field_str op "entityType") ~default:""
let operation op = Option.value (field_str op "operation") ~default:""

(* --- schema checks (malli Upsert-nodes-operations-schema) --- *)

let uuid_string s = Ldb.is_uuid_string s

let validate_uuid_list field_name (xs : string list) =
  List.iter
    (fun s ->
       if not (uuid_string s) then
         fail_api
           (Printf.sprintf
              "Tool arguments are invalid:\n%s must be a uuid string"
              field_name)
           [ (Wire.keyword "errors", Wire.String field_name) ])
    xs

let validate_operation (op : Wire.t) =
  let et = entity_type op and oper = operation op in
  let invalid msg =
    fail_api (Printf.sprintf "Tool arguments are invalid:\n%s" msg)
      [ (Wire.keyword "errors", Wire.String msg) ]
  in
  if not (List.mem oper [ "add"; "edit" ]) then
    invalid "operation must be \"add\" or \"edit\"";
  if not (List.mem et [ "block"; "page"; "tag"; "property" ]) then
    invalid "entityType must be one of block, page, tag, property";
  (match oper, et with
   | "add", "block" ->
       if data_str op "title" = None then
         invalid "add block requires data.title";
       if data_str op "page-id" = None then
         invalid "add block requires data.page-id"
   | "add", ("page" | "tag" | "property") ->
       if data_str op "title" = None then
         invalid (Printf.sprintf "add %s requires data.title" et)
   | "edit", "block" -> (
       match field_str op "id" with
       | Some id when uuid_string id -> ()
       | _ -> invalid "edit block requires a uuid-string id")
   | "edit", _ -> (
       match field_str op "id" with
       | Some id when uuid_string id -> ()
       | _ -> invalid "edit requires a uuid-string id")
   | _ -> ());
  validate_uuid_list "data.tags" (data_str_list op "tags")

(* --- ident construction --- *)

type op_idents =
  { property_idents : (string * string) list
  ; class_idents : (string * string) list
  ; existing_classes : string list (* idents already in db *)
  ; existing_properties : (string * Wire.t) list (* ident -> {cardinality,type} *)
  }

let get_ident idents title =
  match List.assoc_opt title idents with
  | Some i -> i
  | None -> fail_api ("No ident found for " ^ title) []

let get_ident_w idents title = Wire.String (get_ident idents title)

let operations_idents (db : db) (operations : Wire.t list) : op_idents =
  let existing_classes = ref [] in
  let existing_properties = ref [] in
  let property_titles =
    List.filter_map
      (fun op ->
        if entity_type op = "property" && operation op = "add" then
          data_str op "title"
        else None)
      operations
    @ List.concat_map
        (fun op ->
          if entity_type op = "tag" && operation op = "add" then
            data_str_list op "class-properties"
          else [])
        operations
  in
  let property_titles = List.sort_uniq String.compare property_titles in
  let property_idents =
    List.map
      (fun title ->
        if uuid_string title then (
          let ent = entity db (Lookup_ref ("block/uuid", Uuid title)) in
          let ident =
            match ent with Some e -> Ldb.ident_of e | None -> None
          in
          (match ent with
           | Some e when not (Ldb.is_property e) ->
               fail_api
                 (Printf.sprintf "%s is not a property and can't be used as one"
                    (Option.value
                       (Option.bind ent (fun e -> Ldb.string_value e "block/title"))
                       ~default:title))
                 []
           | _ -> ());
          (match ent, ident with
           | Some e, Some id ->
               let card =
                 match Ldb.value e "db/cardinality" with
                 | Some v -> [ (Wire.keyword "db/cardinality", Ds_wire.transit_of_value v) ]
                 | None -> []
               and ty =
                 match Ldb.value e "logseq.property/type" with
                 | Some v -> [ (Wire.keyword "logseq.property/type", Ds_wire.transit_of_value v) ]
                 | None -> []
               in
               existing_properties := (id, Wire.Map (card @ ty)) :: !existing_properties
           | _ -> ());
          (title, Option.value ident ~default:title))
        else
          ( title
          , Db_ident.create_user_property_ident_from_name ~user_namespace:"user.property"
              title ))
      property_titles
  in
  let class_titles =
    List.concat_map
      (fun op ->
        if entity_type op = "tag" && operation op = "add" then
          Option.to_list (data_str op "title") @ data_str_list op "class-extends"
        else [])
      operations
    @ List.concat_map
        (fun op ->
          if entity_type op = "property" && operation op = "add" then
            data_str_list op "property-classes"
          else [])
      operations
    @ List.concat_map
        (fun op ->
          if entity_type op = "block" && operation op = "add" then
            data_str_list op "tags"
          else [])
      operations
  in
  let class_titles = List.sort_uniq String.compare class_titles in
  let class_idents =
    List.map
      (fun title ->
        if uuid_string title then (
          let ent = entity db (Lookup_ref ("block/uuid", Uuid title)) in
          let ident =
            match ent with Some e -> Ldb.ident_of e | None -> None
          in
          (match ent with
           | Some e when not (Ldb.is_class e) ->
               fail_api
                 (Printf.sprintf "%s is not a tag and can't be used as one"
                    (Option.value
                       (Option.bind ent (fun e -> Ldb.string_value e "block/title"))
                       ~default:title))
                 []
           | _ -> ());
          (match ident with
           | Some id -> existing_classes := id :: !existing_classes
           | None -> ());
          (title, Option.value ident ~default:title))
        else
          ( title
          , Db_ident.create_user_class_ident_from_name ~db title ))
      class_titles
  in
  { property_idents
  ; class_idents
  ; existing_classes = !existing_classes
  ; existing_properties = !existing_properties
  }

(* --- op -> import-edn fragments --- *)

let build_add_block (op : Wire.t) (idents : op_idents) : Wire.t =
  let base = [ (Wire.keyword "block/title", Wire.String (Option.value (data_str op "title") ~default:"")) ] in
  match data_str_list op "tags" with
  | [] -> Wire.Map base
  | tags ->
      Wire.Map
        ( base
        @ [ ( Wire.keyword "build/tags"
            , Wire.Array (List.map (get_ident_w idents.class_idents) tags) ) ] )

let ops_new_page_ids (operations : Wire.t list) : (string, unit) Hashtbl.t =
  (* Local :id's of pages added in the same call *)
  let ids = Hashtbl.create 8 in
  List.iter
    (fun op ->
      if entity_type op = "page" && operation op = "add" then
        match field_str op "id" with
        | Some id -> Hashtbl.replace ids id ()
        | None -> ())
    operations;
  ids

let assert_add_block_page_ids (db : db) (operations : Wire.t list) : unit =
  (* page-id must be the :id of a page added in the same call or the uuid of
     an existing page. A page name is not resolved and would otherwise be
     silently dropped. *)
  let new_page_ids = ops_new_page_ids operations in
  List.iter
    (fun op ->
      if entity_type op = "block" && operation op = "add" then
        match data_str op "page-id" with
        | Some page_id ->
            if not (Hashtbl.mem new_page_ids page_id) then (
              if not (uuid_string page_id) then
                fail_api
                  (Printf.sprintf
                     "Block page-id %S must be a page uuid or the id of a page added in the same call"
                     page_id)
                  [ (Wire.keyword "page-id", Wire.String page_id) ];
              match entity db (Lookup_ref ("block/uuid", Uuid page_id)) with
              | Some ent when Entity_util.page ent -> ()
              | _ ->
                  fail_api
                    (Printf.sprintf "Block page-id %S is not an existing page"
                       page_id)
                    [ (Wire.keyword "page-id", Wire.String page_id) ])
        | None -> ())
    operations

let ops_existing_pages_and_blocks (db : db) (operations : Wire.t list)
    (idents : op_idents) : Wire.t list =
  let new_page_ids = ops_new_page_ids operations in
  (* (page-uuid-str, op) pairs for blocks on existing pages *)
  let pairs =
    List.filter_map
      (fun op ->
        if entity_type op = "block" && operation op = "add" then
          match data_str op "page-id" with
          | Some pid when (not (Hashtbl.mem new_page_ids pid)) && uuid_string pid
            -> Some (pid, op)
          | _ -> None
        else if entity_type op = "block" && operation op = "edit" then
          match field_str op "id" with
          | Some id ->
              let block_uuid = id in
              (match entity db (Lookup_ref ("block/uuid", Uuid block_uuid)) with
               | Some ent -> (
                   match Ldb.ref_ent ent "block/page" with
                   | Some page -> (
                       match Ldb.value page "block/uuid" with
                       | Some (Uuid u) -> Some (u, op)
                       | _ -> None)
                   | None ->
                       fail_api
                         "Block edit operation requires a block to have a page."
                         [])
               | None ->
                   fail_api
                     "Block edit operation requires a block to have a page."
                     [])
          | None -> None
        else None)
      operations
  in
  (* group-by page-id preserving op order *)
  let page_ids = List.sort_uniq String.compare (List.map fst pairs) in
  List.map
    (fun pid ->
      let ops =
        List.filter_map (fun (p, op) -> if p = pid then Some op else None) pairs
      in
      Wire.Map
        [ (Wire.keyword "page", Wire.Map [ (Wire.keyword "block/uuid", Wire.Uuid pid) ])
        ; ( Wire.keyword "blocks"
          , Wire.Array
              (List.map
                 (fun op ->
                   if operation op = "add" then build_add_block op idents
                   else
                     let base =
                       [ ( Wire.keyword "block/uuid"
                         , Wire.Uuid (Option.value (field_str op "id") ~default:"") ) ]
                     in
                     match data_str op "title" with
                     | Some t -> Wire.Map (base @ [ (Wire.keyword "block/title", Wire.String t) ])
                     | None -> Wire.Map base)
                 ops) ) ])
    page_ids

let ops_pages_and_blocks (db : db) (operations : Wire.t list)
    (idents : op_idents) : Wire.t list =
  let new_blocks_by_page =
    List.filter_map
      (fun op ->
        if entity_type op = "block" && operation op = "add" then
          match data_str op "page-id" with
          | Some pid -> Some (pid, op)
          | None -> None
        else None)
      operations
  in
  let new_pages =
    List.filter
      (fun op -> entity_type op = "page" && operation op = "add")
      operations
  in
  List.map
    (fun op ->
      let title = Option.value (data_str op "title") ~default:"" in
      let page_entry =
        match
          Date_time_util.journal_title_to_int
            ~formatters:(Date_time_util.safe_journal_title_formatters None)
            title
        with
        | Some journal_day ->
            (Wire.keyword "page", Wire.Map [ (Wire.keyword "build/journal", Wire.Int journal_day) ])
        | None -> (Wire.keyword "page", Wire.Map [ (Wire.keyword "block/title", Wire.String title) ])
      in
      let op_id = field_str op "id" in
      let blocks =
        match op_id with
        | Some id ->
            List.filter_map
              (fun (pid, bop) -> if pid = id then Some (build_add_block bop idents) else None)
              new_blocks_by_page
        | None -> []
      in
      match blocks with
      | [] -> Wire.Map [ page_entry ]
      | _ -> Wire.Map [ page_entry; (Wire.keyword "blocks", Wire.Array blocks) ])
    new_pages
  @ ops_existing_pages_and_blocks db operations idents

let ops_classes (operations : Wire.t list) (idents : op_idents)
    : (Wire.t * Wire.t) list =
  let new_classes =
    List.filter
      (fun op -> entity_type op = "tag" && operation op = "add")
      operations
  in
  let existing =
    List.filter_map
      (fun (title, ident) ->
        if List.mem ident idents.existing_classes then None
        else Some (Wire.String ident, Wire.Map [ (Wire.keyword "block/title", Wire.String title) ]))
      idents.class_idents
  in
  let fresh =
    List.map
      (fun op ->
        let title = Option.value (data_str op "title") ~default:"" in
        let entries = ref [ (Wire.keyword "block/title", Wire.String title) ] in
        (match data_str_list op "class-extends" with
         | [] -> ()
         | xs ->
             entries :=
               !entries
               @ [ ( Wire.keyword "build/class-extends"
                   , Wire.Array (List.map (get_ident_w idents.class_idents) xs) ) ]);
        (match data_str_list op "class-properties" with
         | [] -> ()
         | xs ->
             entries :=
               !entries
               @ [ ( Wire.keyword "build/class-properties"
                   , Wire.Array (List.map (get_ident_w idents.property_idents) xs) ) ]);
        (get_ident_w idents.class_idents title, Wire.Map !entries))
      new_classes
  in
  existing @ fresh

let user_built_in_property_types =
  [ "default"; "number"; "date"; "datetime"; "checkbox"; "url"; "node"; "asset" ]

let ops_properties (operations : Wire.t list) (idents : op_idents)
    : (Wire.t * Wire.t) list =
  let new_properties =
    List.filter
      (fun op -> entity_type op = "property" && operation op = "add")
      operations
  in
  let fresh =
    List.map
      (fun op ->
        let title = Option.value (data_str op "title") ~default:"" in
        let entries = ref [ (Wire.keyword "block/title", Wire.String title) ] in
        (match data_str op "property-type" with
         | Some pt when List.mem pt user_built_in_property_types ->
             entries := !entries @ [ (Wire.keyword "logseq.property/type", Wire.keyword pt) ]
         | _ -> ());
        (match data_str op "property-cardinality" with
         | Some "many" ->
             entries := !entries @ [ (Wire.keyword "db/cardinality", Wire.keyword "db.cardinality/many") ]
         | _ -> ());
        (match data_str_list op "property-classes" with
         | [] -> ()
         | xs ->
             entries :=
               !entries
               @ [ ( Wire.keyword "build/property-classes"
                   , Wire.Array (List.map (get_ident_w idents.class_idents) xs) )
                 ; (Wire.keyword "logseq.property/type", Wire.keyword "node") ]);
        (get_ident_w idents.property_idents title, Wire.Map !entries))
      new_properties
  in
  List.map (fun (id, m) -> (Wire.String id, m)) idents.existing_properties
  @ fresh

(* --- validate-import-edn --- *)

let wire_map_entries = function Wire.Map kvs -> kvs | _ -> []

let map_title (m : Wire.t) : string option =
  match Wire.get "block/title" m with
  | Some (Wire.String s) -> Some s
  | _ -> None

let entity_type_name = function
  | "property" -> "Property"
  | "tag" -> "Tag"
  | _ -> "Page"

let validate_one etype title (m : Wire.t) =
  (* cljs wraps validator ex-info into "<Entity-type> \"title\" is
     invalid: <msg>" *)
  let wrap f =
    try f ()
    with
    | Outliner_validate.Notification w ->
        let msg =
          match Wire.get "message" w with
          | Some (Wire.String s) -> s
          | _ -> "validation failed"
        in
        fail_api
          (Printf.sprintf "%s %s is invalid: %s" (entity_type_name etype)
             (Printf.sprintf "%S" title) msg)
          [ (Wire.keyword "entity-type", Wire.keyword etype)
          ; (Wire.keyword "title", Wire.String title)
          ; (Wire.keyword "entity-map", m) ]
    | Api_error (msg, data) ->
        fail_api
          (Printf.sprintf "%s %s is invalid: %s" (entity_type_name etype)
             (Printf.sprintf "%S" title) msg)
          data
  in
  (match etype with
   | "property" ->
       wrap (fun () -> Outliner_validate.validate_property_title title)
   | _ -> ());
  wrap (fun () -> Outliner_validate.validate_page_title_characters title);
  wrap (fun () -> Outliner_validate.validate_page_title title)

let validate_import_edn (import_edn : Wire.t) : unit =
  let properties =
    match Wire.get "properties" import_edn with
    | Some (Wire.Map kvs) -> List.map snd kvs
    | _ -> []
  and classes =
    match Wire.get "classes" import_edn with
    | Some (Wire.Map kvs) -> List.map snd kvs
    | _ -> []
  and pages =
    match Wire.get "pages-and-blocks" import_edn with
    | Some (Wire.Array xs | Wire.List xs) ->
        List.filter_map
          (fun item -> match Wire.get "page" item with Some p -> Some p | None -> None)
          xs
    | _ -> []
  in
  List.iter
    (fun m ->
      match map_title m with
      | Some title -> validate_one "property" title m
      | None -> ())
    (List.filter (fun m -> map_title m <> None) properties);
  List.iter
    (fun m ->
      match map_title m with
      | Some title -> validate_one "tag" title m
      | None -> ())
    classes;
  List.iter
    (fun m ->
      match map_title m with
      | Some title -> validate_one "page" title m
      | None -> ())
    pages

(* --- build-upsert-nodes-edn --- *)

let build_upsert_nodes_edn (db : db) (operations : Wire.t list) : Wire.t =
  List.iter
    (fun op ->
      if
        List.mem (entity_type op) [ "page"; "tag"; "property" ]
        && operation op = "edit"
      then
        fail_api "Editing a page, tag or property isn't supported yet" [])
    operations;
  (* normalize tag titles from :data :name *)
  let operations =
    List.map
      (fun op ->
        if entity_type op = "tag" && operation op = "add" then
          match data_str op "title" with
          | Some _ -> op
          | None -> (
              match data_str op "name" with
              | Some name ->
                  let d = data_of op in
                  let d' =
                    Wire.Map
                      (wire_map_entries d @ [ (Wire.keyword "title", Wire.String name) ])
                  in
                  Wire.Map
                    (List.map
                       (fun (k, v) ->
                         if Wire.key_matches "data" k then (k, d') else (k, v))
                       (wire_map_entries op))
              | None -> op)
        else op)
      operations
  in
  List.iter validate_operation operations;
  assert_add_block_page_ids db operations;
  let idents = operations_idents db operations in
  let pages_and_blocks = ops_pages_and_blocks db operations idents in
  let classes = ops_classes operations idents in
  let properties = ops_properties operations idents in
  let import_edn =
    Wire.Map
      ( (match pages_and_blocks with
         | [] -> []
         | xs -> [ (Wire.keyword "pages-and-blocks", Wire.Array xs) ])
      @ (match classes with
         | [] -> []
         | xs -> [ (Wire.keyword "classes", Wire.Map xs) ])
      @
      match properties with
      | [] -> []
      | xs -> [ (Wire.keyword "properties", Wire.Map xs) ] )
  in
  validate_import_edn import_edn;
  import_edn


(* --- insertBlockTree and moveBlocks tool planning --- *)

let invalid_input message = fail_api message []

let seq_field m k =
  match field m k with
  | Some (Wire.Array xs | Wire.List xs | Wire.Set xs) -> Some xs
  | Some _ -> Some []
  | None -> None

let live_node (db : db) (label : string) (id : string option) : entity =
  match id with
  | Some id when Ldb.is_uuid_string id -> (
      match entity db (Lookup_ref ("block/uuid", Uuid id)) with
      | Some e when not (Ldb.recycled e) -> e
      | _ ->
          invalid_input
            (Printf.sprintf "%s %S doesn't exist" label id))
  | _ ->
      invalid_input
        (Printf.sprintf "%s %s must be a uuid string" label
           (match id with Some id -> Printf.sprintf "%S" id | None -> "null"))

type planned_node =
  { pn_title : string
  ; pn_uuid : string
  ; pn_children : planned_node list }

let rec read_block_nodes (db : db) (seen : (string, unit) Hashtbl.t)
    (nodes : Wire.t list) : planned_node list =
  if nodes = [] then invalid_input "blocks and children must be non-empty arrays";
  List.map
    (fun node ->
      let title =
        match field_str node "title" with
        | Some title when Unicode.trim title <> "" -> title
        | _ -> invalid_input "Every block needs a non-blank title"
      in
      let uuid =
        match field node "uuid" with
        | Some (Wire.String id) ->
            if not (Ldb.is_uuid_string id) then
              invalid_input
                (Printf.sprintf "Block uuid %S must be a uuid string" id);
            if Hashtbl.mem seen id
               || entity db (Lookup_ref ("block/uuid", Uuid id)) <> None
            then invalid_input (Printf.sprintf "Block uuid %s is already used" id);
            Hashtbl.replace seen id ();
            id
        | None ->
            let id = Uuid_gen.uuid () in
            Hashtbl.replace seen id ();
            id
        | Some _ ->
            invalid_input "Block uuid must be a uuid string"
      in
      let children =
        match seq_field node "children" with
        | Some xs -> read_block_nodes db seen xs
        | None -> []
      in
      { pn_title = title; pn_uuid = uuid; pn_children = children })
    nodes

(* Inner texts of [[refs]], excluding #[[tags]]. *)
let title_ref_values (title : string) : string list =
  let n = String.length title in
  let rec find_close i =
    if i + 1 >= n then None
    else if title.[i] = ']' && title.[i + 1] = ']' then Some i
    else find_close (i + 1)
  in
  let rec scan i acc =
    if i + 1 >= n then List.rev acc
    else if title.[i] = '[' && title.[i + 1] = '[' then
      match find_close (i + 2) with
      | Some close ->
          let value = String.sub title (i + 2) (close - i - 2) in
          let tagged = i > 0 && title.[i - 1] = '#' in
          let acc =
            if (not tagged) && Unicode.trim value <> "" && not (List.mem value acc)
            then value :: acc
            else acc
          in
          scan (close + 2) acc
      | None -> List.rev acc
    else scan (i + 1) acc
  in
  scan 0 []

let namespace_parts title =
  String.split_on_char '/' title
  |> List.map Unicode.trim
  |> List.filter (fun part -> part <> "")

let existing_namespace_page (db : db) (title : string) : entity option =
  match namespace_parts title with
  | [] -> None
  | root :: parts -> (
      match Ldb.get_page db (String root) with
      | None -> None
      | Some root_page ->
          let rec walk parent = function
            | [] -> Some parent
            | part :: rest ->
                let page_name = Ldb.page_name_sanity_lc part in
                (match
                   List.find_opt
                     (fun child -> Ldb.string_value child "block/name" = Some page_name)
                     (Ldb.ref_ents parent "block/_parent")
                 with
                 | Some child -> walk child rest
                 | None -> None)
          in
          walk root_page parts)

let planner_exn_message = function
  | Dispatcher.Exn_info (message, _) -> message
  | Outliner_validate.Notification payload -> (
      match Wire.get "message" payload with
      | Some (Wire.String message) -> message
      | _ -> "validation failed")
  | e -> Printexc.to_string e

let journal_formatters (db : db) =
  let configured =
    match entity db (Ident "logseq.class/Journal") with
    | Some e -> Ldb.string_value e "logseq.property.journal/title-format"
    | None -> None
  in
  Date_time_util.safe_journal_title_formatters configured

let ensure_page (preview : conn) (new_pages : (string * string) list ref)
    (title : string) ~(namespaced : bool) : string =
  let db = Conn.db preview in
  let existing =
    if namespaced then existing_namespace_page db title
    else Ldb.get_page db (String title)
  in
  match existing with
  | Some page when not (Ldb.recycled page) -> (
      match Ldb.uuid_value page "block/uuid" with
      | Some uuid -> uuid
      | None -> invalid_input (Printf.sprintf "[[%s]] can't be created" title))
  | _ ->
      let planned_uuid = Uuid_gen.uuid () in
      let _title, page_uuid =
        try
          Outliner_page.create_bang preview title
            ~opts:(fun () ->
              Outliner_page.create (Conn.db preview) title ~uuid:planned_uuid
                ~split_namespace:true ())
            ()
        with e ->
          invalid_input
            (Printf.sprintf "[[%s]] can't be created: %s" title
               (planner_exn_message e))
      in
      let page_uuid =
        match page_uuid with
        | Some uuid -> uuid
        | None -> invalid_input (Printf.sprintf "[[%s]] can't be created" title)
      in
      if namespaced then begin
        match existing_namespace_page (Conn.db preview) title with
        | Some leaf when Ldb.uuid_value leaf "block/uuid" = Some page_uuid -> ()
        | _ ->
            invalid_input
              (Printf.sprintf "[[%s]] resolved outside the requested namespace" title)
      end;
      new_pages := (title, page_uuid) :: !new_pages;
      page_uuid

let ensure_namespace_page preview new_pages title =
  match namespace_parts title with
  | [] -> invalid_input (Printf.sprintf "[[%s]] isn't a page name" title)
  | parts ->
      let rec prefixes acc = function
        | [] -> List.rev acc
        | part :: rest ->
            let prefix =
              match acc with
              | [] -> part
              | last :: _ -> last ^ "/" ^ part
            in
            prefixes (prefix :: acc) rest
      in
      let uuids =
        List.map
          (fun prefix -> ensure_page preview new_pages prefix ~namespaced:true)
          (prefixes [] parts)
      in
      List.hd (List.rev uuids)

let resolve_title_ref preview new_pages raw_value : string * string =
  let value = Unicode.trim raw_value in
  let uuid =
    if Ldb.is_uuid_string value then
      match entity (Conn.db preview) (Lookup_ref ("block/uuid", Uuid value)) with
      | Some e when not (Ldb.recycled e) -> (
          match Ldb.uuid_value e "block/uuid" with
          | Some uuid -> uuid
          | None -> invalid_input (Printf.sprintf "[[%s]] doesn't refer to an existing node" value))
      | _ -> invalid_input (Printf.sprintf "[[%s]] doesn't refer to an existing node" value)
    else
      let journal_day =
        Date_time_util.journal_title_to_int
          ~formatters:(journal_formatters (Conn.db preview)) value
      in
      if journal_day = None && Ns_util.namespace_page (Some value) then
        ensure_namespace_page preview new_pages value
      else ensure_page preview new_pages value ~namespaced:false
  in
  (uuid, raw_value)

let distinct_preserving xs =
  let seen = Hashtbl.create (List.length xs) in
  List.filter
    (fun x ->
      if Hashtbl.mem seen x then false
      else (Hashtbl.replace seen x (); true))
    xs

let planned_block_wire preview new_pages node : Wire.t =
  let resolved =
    List.map (resolve_title_ref preview new_pages) (title_ref_values node.pn_title)
  in
  let refs = distinct_preserving (List.map fst resolved) in
  let replacement_values =
    List.map
      (fun (uuid, raw) ->
        Map [ Keyword "block/uuid", Uuid uuid; Keyword "block/title", String raw ])
      resolved
  in
  let title =
    Db_content.title_ref_to_id_ref ~replace_tag:false node.pn_title replacement_values
  in
  Wire.Map
    ([ (Wire.keyword "block/uuid", Wire.Uuid node.pn_uuid)
     ; (Wire.keyword "block/title", Wire.String title)
     ; (Wire.keyword "block/level", Wire.Int 1) ]
     @
     match refs with
     | [] -> []
     | refs ->
         [ ( Wire.keyword "block/refs"
           , Wire.Array
               (List.map
                  (fun uuid -> Wire.Array [ Wire.Keyword "block/uuid"; Wire.Uuid uuid ])
                  refs) ) ])

let insert_opts_wire position_opt : Wire.t =
  Wire.Map
    ([ (Wire.keyword "keep-uuid?", Wire.Bool true)
     ; (Wire.keyword "replace-empty-target?", Wire.Bool false)
     ; (Wire.keyword "outliner-real-op", Wire.Keyword "insert-block-tree") ]
     @
     match position_opt with
     | Some position -> [ (Wire.keyword "relative-position", Wire.String position) ]
     | None ->
         [ (Wire.keyword "sibling?", Wire.Bool false)
         ; (Wire.keyword "bottom?", Wire.Bool true) ])

let rec insert_ops_wire preview new_pages nodes target_uuid opts : Wire.t list =
  Wire.Map
    [ ( Wire.keyword "blocks"
      , Wire.Array (List.map (planned_block_wire preview new_pages) nodes) )
    ; (Wire.keyword "target-id", Wire.Uuid target_uuid)
    ; (Wire.keyword "opts", opts) ]
  :: List.concat_map
       (fun node ->
         if node.pn_children = [] then []
         else
           insert_ops_wire preview new_pages node.pn_children node.pn_uuid
             (insert_opts_wire None))
       nodes

let rec result_tree_wire nodes : Wire.t list =
  List.map
    (fun node ->
      Wire.Map
        ([ (Wire.keyword "uuid", Wire.String node.pn_uuid)
         ; (Wire.keyword "title", Wire.String node.pn_title) ]
         @
         match node.pn_children with
         | [] -> []
         | children -> [ (Wire.keyword "children", Wire.Array (result_tree_wire children)) ]))
    nodes

let insert_position = function
  | None | Some "append" -> Some "last-child"
  | Some "prepend" -> Some "first-child"
  | Some "before" -> Some "before"
  | Some "after" -> Some "after"
  | Some _ -> None

let build_insert_block_tree (db : db) (args : Wire.t) : Wire.t =
  let target = live_node db "targetId" (field_str args "targetId") in
  let position =
    let requested =
      match field args "position" with
      | None | Some Wire.Nil -> None
      | Some (Wire.String p) -> Some p
      | Some _ -> invalid_input "position must be a string"
    in
    match insert_position requested with
    | Some position -> position
    | None ->
        invalid_input
          (Printf.sprintf "position %s must be one of append, prepend, before or after"
             (match field args "position" with
              | Some (Wire.String p) -> Printf.sprintf "%S" p
              | _ -> "null"))
  in
  let nodes =
    match seq_field args "blocks" with
    | Some xs -> read_block_nodes db (Hashtbl.create 8) xs
    | None -> invalid_input "blocks and children must be non-empty arrays"
  in
  let target', opts =
    match Outliner_core.resolve_position db target position () with
    | Some resolved -> resolved
    | None ->
        invalid_input
          (Printf.sprintf "position %s can't be used with a page or property value target"
             position)
  in
  if not (Outliner_core.insert_allowed db target' opts) then
    invalid_input
      "Blocks can't be inserted here: the target is a property value that can't have children";
  let target_uuid = Option.get (Ldb.uuid_value target "block/uuid") in
  let preview = conn_from_db { db with storage_ref = None } in
  let new_pages = ref [] in
  let inserts =
    insert_ops_wire preview new_pages nodes target_uuid
      (insert_opts_wire (Some position))
  in
  Wire.Map
    [ ( Wire.keyword "pages"
      , Wire.Array
          (List.rev_map
             (fun (title, uuid) ->
               Wire.Map
                 [ (Wire.keyword "title", Wire.String title)
                 ; (Wire.keyword "uuid", Wire.Uuid uuid) ])
             !new_pages) )
    ; (Wire.keyword "inserts", Wire.Array inserts)
    ; (Wire.keyword "blocks", Wire.Array (result_tree_wire nodes)) ]

let move_positions = [ "before"; "after"; "first-child"; "last-child" ]

let build_move_blocks (db : db) (args : Wire.t) : Wire.t =
  let block_ids =
    match seq_field args "blockIds" with
    | Some xs when xs <> [] ->
        List.map
          (function
            | Wire.String id when Ldb.is_uuid_string id -> id
            | Wire.Uuid id -> id
            | _ -> invalid_input "blockIds items must be uuid strings")
          xs
    | _ -> invalid_input "blockIds must be a non-empty array"
  in
  if List.length block_ids <> List.length (distinct_preserving block_ids) then
    invalid_input "blockIds must not repeat a block";
  let position =
    match field_str args "position" with
    | Some position when List.mem position move_positions -> position
    | _ ->
        invalid_input
          (Printf.sprintf "position %s must be one of before, after, first-child or last-child"
             (match field args "position" with
              | Some (Wire.String p) -> Printf.sprintf "%S" p
              | _ -> "null"))
  in
  let blocks =
    List.map (fun id -> live_node db "blockIds item" (Some id)) block_ids
  in
  let target = live_node db "targetId" (field_str args "targetId") in
  (match List.find_opt Entity_util.page blocks with
   | Some page ->
       invalid_input
         (Printf.sprintf "Page %S can't be moved"
            (Option.value (Ldb.string_value page "block/title") ~default:""))
   | None -> ());
  if List.exists Outliner_validate.built_in_entity blocks then
    invalid_input "Built-in nodes can't be moved";
  let moving_ids = List.map (fun (e : entity) -> e.id) blocks in
  if List.mem target.id moving_ids then
    invalid_input "targetId can't be one of blockIds";
  let target_uuid = Option.get (Ldb.uuid_value target "block/uuid") in
  if
    List.exists
      (fun (parent : entity) -> List.mem parent.id moving_ids)
      (Ldb.get_block_parents db target_uuid)
  then invalid_input "A block can't be moved into its own children";
  let target', opts =
    match Outliner_core.resolve_position db target position ~moving_ids () with
    | Some resolved -> resolved
    | None ->
        invalid_input
          (Printf.sprintf "position %s can't be used with a page or property value target"
             position)
  in
  if not (Outliner_core.move_allowed db blocks target' opts) then
    invalid_input
      "Blocks can't be moved here: check comments, property targets and nonconsecutive property selections";
  Wire.Map
    [ ( Wire.keyword "block-ids"
      , Wire.Array (List.map (fun id -> Wire.Uuid id) block_ids) )
    ; (Wire.keyword "target-id", Wire.Uuid target_uuid)
    ; ( Wire.keyword "opts"
      , Wire.Map [ (Wire.keyword "relative-position", Wire.String position) ] ) ]
