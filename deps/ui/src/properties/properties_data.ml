(* Data access for the properties UI: wire-value helpers over the
   get-display-properties / get-bidirectional-properties endpoints, the
   outliner ops the cljs handlers use, and row/choice decode.

   Property data intentionally lives outside Model (the worker owns it);
   we call thread-api endpoints directly, same as sdk_*. *)

open Promise_ext
module W = Wire

let repo () = W.String (Runtime.repo ())

(* ---------- generic wire accessors ---------- *)

let getf m key = W.get m key
let gets m key = W.map_get_string m key
let geti m key = W.map_get_int m key
let getu m key = W.map_get_uuid m key

(* int-keyed wire maps (extends-by-class-id, structured-children-by-class-id) *)
let int_map_get m id =
  match m with W.Map kvs -> List.assoc_opt (W.Int id) kvs | _ -> None

let getb m key =
  match W.get m key with Some (W.Bool b) -> b | _ -> false

let getk m key =
  match W.get m key with Some (W.Keyword s) -> Some s | _ -> None



(* unwrap datascript/Entity tagged maps *)
let untag = function W.Tagged (_, inner) -> inner | w -> w

(* ---------- entity helpers ---------- *)

let entity_id_of w = geti (untag w) "db/id"
let entity_uuid_of w = getu (untag w) "block/uuid"
let entity_title_of w = gets (untag w) "block/title"

(* [:db/ident {:db/id n}] lookup-ref forms appear in class schema lists;
   resolve to the db/id either way. *)
let ident_entry_id w =
  match w with
  | W.Map _ -> geti w "db/id"
  | _ -> None

let ident_entry_ident w =
  match w with W.Map _ -> getk w "db/ident" | _ -> None

(* The tag idents of an entity — "block/tags" is a set of {db/ident}. *)
let tag_idents entity =
  match getf (untag entity) "block/tags" with
  | Some w ->
      List.filter_map
        (fun item -> getk (untag item) "db/ident")
        (W.elems w)
  | None -> []

(* ---------- display-property rows ---------- *)

(* A row is Map {property-id: kw, property: display-map, value}. *)
let row_ident row = Option.bind (getf row "property-id") W.as_keyword
let row_prop row = Option.value ~default:W.Nil (getf row "property")

(* scalar property values (number/date/datetime/checkbox) arrive as a
   value-entity map whose scalar lives under logseq.property/value —
   same unwrap as positioned_rows. Node refs carry block/title instead
   and pass through. *)
let row_value row =
  match getf row "value" with
  | Some (W.Map _ as m) ->
      Option.value ~default:m (getf m "logseq.property/value")
  | Some v -> v
  | None -> W.Nil
let row_title row =
  let prop = row_prop row in
  let fallback = gets prop "block/title" |> Option.value ~default:"" in
  I18n.built_in_display_title ?ident:(getk prop "db/ident") ~fallback ()

let row_type row =
  getk (row_prop row) "logseq.property/type"
  |> Option.value ~default:"default"

let value_type_icon = function
  | "number" -> Some "number"
  | "date" | "datetime" -> Some "calendar"
  | "checkbox" -> Some "checkbox"
  | "url" -> Some "link"
  | "property" -> Some "letter-p"
  | "page" -> Some "page"
  | "node" -> Some "point-filled"
  | "asset" -> Some "letter-a"
  | _ -> None
let property_type_icon ident typ =
  if ident = "block/tags" then Some "hash"
  else if Str_util.starts_with ident "plugin." then Some "puzzle"
  else value_type_icon typ

let row_many row =
  match getk (row_prop row) "db/cardinality" with
  | Some "db.cardinality/many" | Some "many" -> true
  | _ -> false

let row_supports_many row =
  List.mem (row_type row) ["default"; "number"; "url"; "date"; "node"; "asset"]

let row_supports_choices row =
  List.mem (row_type row) ["default"; "number"; "url"]

let row_with_value row value =
  match row with
  | W.Map fields ->
      W.Map ((W.String "value", value) :: List.filter (fun (key, _) ->
        key <> W.String "value" && key <> W.Keyword "value") fields)
  | _ -> invalid_arg "Properties_data.row_with_value"

let row_closed_values row =
  match getf (row_prop row) "property/closed-values" with
  | Some w -> W.elems w
  | None -> []

let row_is_class_schema row = getb row "schema?"

let description_ident = "logseq.property/description"

let row_description row =
  getf (row_prop row) description_ident |> Option.value ~default:W.Nil

let row_hidden row =
  getb (row_prop row) "logseq.property/hide?"

let row_hide_empty row =
  getb (row_prop row) "logseq.property/hide-empty-value"

(* ui-position enum name (cljs :block-left), the value the worker's enum
   schema accepts *)
let row_position row =
  let enum_name s =
    match String.rindex_opt s '/' with
    | Some i -> String.sub s (i + 1) (String.length s - i - 1)
    | None -> s
  in
  enum_name @@
  match getf (row_prop row) "logseq.property/ui-position" with
  | Some w -> (
      match untag w with
      | W.Map _ as m ->
          Option.value (getk m "db/ident")
            ~default:"properties"
      | W.Keyword s | W.String s -> s
      | _ -> "properties")
  | None -> "properties"

(* cljs resolved-property-value-for-render: when the block has no own
   value, the property's :logseq.property/default-value renders instead *)
let row_effective_value row =
  let v = row_value row in
  let empty =
    match v with
    | W.Nil -> true
    | W.Set [] | W.Array [] | W.List [] -> true
    | _ -> false
  in
  if empty then
    match getf (row_prop row) "logseq.property/default-value" with
    | Some d -> d
    | None -> v
  else v

(* like row_effective_value but returns a row with the value substituted,
   so all cell renderers see the default *)
let row_with_effective_value row =
  match row with
  | W.Map kvs ->
      let eff = row_effective_value row in
      if eff = row_value row then row
      else
        W.Map
          ((W.String "value", eff) :: List.filter_map
             (fun (k, v) ->
               match k with
               | W.Keyword "value" | W.String "value" -> None
               | _ -> Some (k, v))
             kvs)
  | _ -> row

(* A display row's value for ref types is a ref_value_summary map or a
   set of them; plain types come through as scalars. *)
let value_is_ref = function W.Map _ | W.Set _ | W.Array _ | W.List _ -> true | _ -> false

let ref_uuid w = entity_uuid_of w
let ref_dbid w = entity_id_of w

(* cljs entity/class?: entity tagged with :logseq.class/Tag *)
let ref_is_class w =
  let w = untag w in
  match getf w "block/tags" with
  | Some tags ->
      List.exists
        (function
          | W.Keyword "logseq.class/Tag" -> true
          | t -> getk (untag t) "db/ident" = Some "logseq.class/Tag")
        (W.elems tags)
  | None -> false

let ref_is_page w =
  match getf (untag w) "block/name" with
  | Some _ -> true
  | None -> false

let ref_has_tags w =
  match getf (untag w) "block/tags" with
  | Some tags -> W.elems tags <> []
  | None -> false

(* cljs entity/page? || (seq (:block/tags value)) gates the reference
   page menu in property values. *)
let ref_has_page_menu w = ref_is_page w || ref_has_tags w

let value_elems w =
  match w with
  | W.Set l | W.List l | W.Array l -> l
  | W.Nil -> []
  | other -> [ other ]

let number_of_text text =
  match Float.of_string_opt (String.trim text) with
  | Some n when Float.is_finite n -> Some n
  | _ -> None

let display_float f =
  if Float.is_integer f && f >= float_of_int min_int && f < -. (float_of_int min_int)
  then string_of_int (int_of_float f)
  else string_of_float f

let rec ref_title w =
  let w = untag w in
  let fallback =
    match gets w "block/title" with
    | Some t -> t
    | None -> (
        match getf w "logseq.property/value" with
        | Some value -> value_display value
        | None -> Option.value ~default:"" (gets w "block/name"))
  in
  I18n.built_in_display_title ?ident:(getk w "db/ident") ~fallback ()

and value_display w =
  match w with
  | W.Nil -> ""
  | W.Bool b -> if b then "true" else "false"
  | W.Int n -> string_of_int n
  | W.Int64 n -> Int64.to_string n
  | W.Float f -> display_float f
  | W.String s -> s
  | W.Keyword s -> s
  | W.Map _ ->
      let title = ref_title w in
      if title <> "" then title
      else
        let rec literal = function
          | W.Nil -> "nil"
          | W.Bool b -> if b then "true" else "false"
          | W.Int n -> string_of_int n
          | W.Int64 n -> Int64.to_string n
          | W.Float f -> display_float f
          | W.String s -> s
          | W.Keyword s -> ":" ^ s
          | W.Map entries ->
              "{"
              ^ String.concat ", "
                  (List.map
                     (fun (key, value) -> literal key ^ " " ^ literal value)
                     entries)
              ^ "}"
          | W.Set values | W.List values | W.Array values ->
              "[" ^ String.concat ", " (List.map literal values) ^ "]"
          | other -> value_display other
        in
        literal w
  | W.Set l | W.List l | W.Array l ->
      List.map value_display l |> String.concat ", "
  | W.Tagged (_, inner) -> value_display inner
  | other -> Option.value ~default:"" (W.as_string other)

let choice_label choice =
  let title = match untag choice with
    | W.Map _ -> ref_title choice
    | value -> value_display value
  in
  if String.trim title = "" then I18n.t "ui/empty" else title

let property_value_options values =
  List.filter_map (fun option ->
    Option.bind (getf option "value") (fun value ->
      Option.map (fun id ->
        id, value_display (Option.get (getf option "label")))
        (entity_id_of value))) values

let empty_placeholder_p w =
  match untag w with
  | W.Keyword "logseq.property/empty-placeholder" -> true
  | W.Map _ as value -> getk value "db/ident" = Some "logseq.property/empty-placeholder"
  | _ -> false

let value_empty_p w =
  match untag w with
  | W.Nil -> true
  | W.String s -> String.trim s = ""
  | W.Set l | W.List l | W.Array l -> List.for_all empty_placeholder_p l
  | value -> empty_placeholder_p value

let text_value_blocks value =
  value_elems value
  |> List.filter_map (fun value ->
    if empty_placeholder_p value then None
    else Option.map (fun uuid -> uuid, value) (ref_uuid value))
  |> List.stable_sort (fun (a, left) (b, right) ->
       match gets (untag left) "block/order", gets (untag right) "block/order" with
       | None, None -> 0
       | x, y -> compare (x, a) (y, b))

(* ---------- endpoints ---------- *)

let invoke name args =
  Runtime.invoke ("thread-api/" ^ name) args

let hide_empty_properties (model : Model.t) =
  W.get model.graph_config "ui/hide-empty-properties?" = Some (W.Bool true)

let hide_empty_option () =
  W.Keyword "state-hide-empty-properties?", W.Bool (hide_empty_properties (Runtime.model ()))

(* opts map for get-display-properties. *)
let display_opts ~page_title ~tag_dialog =
  W.Map
    [ (W.Keyword "gallery-view?", W.Bool false)
    ; (W.Keyword "page-title?", W.Bool page_title)
    ; (W.Keyword "tag-dialog?", W.Bool tag_dialog)
    ; (W.Keyword "publishing?", W.Bool (Ui_services.env_publishing ()))
    ; hide_empty_option ()
    ]

let display_props ?(page_title = false) ?(tag_dialog = false) ~show_hidden block_ref =
  invoke "get-display-properties"
    [ repo ()
    ; W.Map
        [ (W.Keyword "block", block_ref)
        ; ( W.Keyword "opts"
          , display_opts ~page_title ~tag_dialog )
        ; ( W.Keyword "show-empty-and-hidden-properties?"
          , W.Bool show_hidden )
        ]
    ]

(* positioned-rows block_wire position — synthesize display rows
   {property-id, property, value} for the idents the worker grouped
   under POSITION (its render_property_position gating already applied).
   Values come straight off the block's own attrs. *)
let positioned_rows block_wire position =
  match getf block_wire "block.temp/positioned-properties" with
  | Some positioned -> (
      match getf positioned position with
      | Some props_w ->
          List.filter_map
            (fun prop ->
              match getk prop "db/ident" with
              | Some ident ->
                  let value =
                    match getf block_wire ident with
                    | Some (W.Map _ as m) -> (
                        (* scalar property values live in a value
                           entity: {db/id, block/uuid,
                           logseq.property/value} *)
                        match getf m "logseq.property/value" with
                        | Some v -> v
                        | None -> m)
                    | Some v -> v
                    | None -> W.Nil
                  in
                  Some
                    (W.Map
                       [ (W.String "property-id", W.Keyword ident)
                       ; (W.String "property", prop)
                       ; (W.String "value", value) ])
              | None -> None)
            (W.elems props_w)
      | None -> [])
  | None -> []

let split_display wire =
  let rows =
    match W.get wire "full-properties" with
    | Some w -> W.elems w
    | None -> []
  in
  let hidden =
    match W.get wire "hidden-properties" with
    | Some w -> W.elems w
    | None -> []
  in
  (rows, hidden)

let bidirectional target_id =
  invoke "get-bidirectional-properties"
    [ repo ()
    ; W.Map [ (W.Keyword "target-id", W.Int target_id) ]
    ]

let property_values ~property_ident ~block =
  invoke "get-property-values"
    [ repo ()
    ; W.Map
        [ (W.Keyword "property-ident", W.Keyword property_ident)
        ; (W.Keyword "block", block)
        ]
    ]

let closed_values property_ref =
  invoke "get-property-closed-values" [ repo (); property_ref ]

let reorder_closed_value ~ident ~source ~target ~after =
  invoke "reorder-property-closed-value"
    [repo (); W.Keyword ident; W.Uuid source; W.Uuid target; W.Bool after]

(* cljs db-async/<get-property-node-selector-data {property block} *)
let node_selector_data ?node_limit ~choices_only ~property_id ~block () =
  invoke "get-property-node-selector-data"
    [ repo ()
    ; W.Map
        ([ (W.Keyword "property", W.Int property_id)
         ; (W.Keyword "block", block)
         ; (W.Keyword "node-choices-only?", W.Bool choices_only)
         ]
         @ (match node_limit with
            | Some limit -> [ W.Keyword "node-limit", W.Int limit ]
            | None -> []))
    ]

(* cljs search/block-search node-picker options — returns a bare array of
   result maps ({db/id, block/uuid, block/title, page?, ...}). *)
let search_blocks ?(limit = 20) ?node_class_ids q =
  invoke "search-blocks"
    [ repo ()
    ; W.String q
    ; W.Map
        ([ (W.Keyword "limit", W.Int limit)
         ; (W.Keyword "enable-snippet?", W.Bool false)
         ; (W.Keyword "include-breadcrumb?", W.Bool true)
         ; (W.Keyword "built-in?", W.Bool false)
         ; (W.Keyword "node-picker?", W.Bool true)
         ]
         @ (match node_class_ids with
            | Some ids ->
                [ W.Keyword "node-class-ids"
                , W.Array (List.map (fun id -> W.Int id) ids) ]
            | None -> []))
    ]

let all_properties block =
  invoke "get-all-properties"
    [ repo ()
    ; W.Map
        [ (W.Keyword "remove-ui-non-suitable-properties?", W.Bool true)
        ; (W.Keyword "block", block)
        ]
    ]

(* cljs property-handler/get-class-property-choices: unlike block/page
   property pickers, class-schema choices are unscoped by the class block;
   the UI excludes class/configuration properties itself. *)
let all_properties_unscoped () =
  invoke "get-all-properties"
    [ repo ()
    ; W.Map
        [ (W.Keyword "remove-ui-non-suitable-properties?", W.Bool true)
        ]
    ]

let class_properties entity_ref =
  invoke "get-class-properties" [ repo (); entity_ref ]

let all_classes () =
  invoke "get-all-classes"
    [ repo ()
    ; W.Map
        [ (W.Keyword "except-root-class?", W.Bool true)
        ; (W.Keyword "except-private-tags?", W.Bool false)
        ]
    ]

(* page-summary for a journal day ({db/id, block/title, ...}) *)

(* worker entity-of-arg rejects a bare Uuid — pass a [:block/uuid _]
   lookup-ref wherever an endpoint arg is an entity ref *)
let uuid_ref uuid = W.List [ W.Keyword "block/uuid"; W.Uuid uuid ]

(* resolve any entity by uuid string / db/id / title-ish ref *)
let entity ref_wire = invoke "entity" [ repo (); ref_wire ]

let entity_by_uuid uuid = entity (uuid_ref uuid)

let displays_checkbox owner property_id =
  match getf (untag owner) "logseq.property/checkbox-display-properties" with
  | None -> false
  | Some refs -> List.exists (fun entry ->
      match untag entry with
      | W.Int id -> id = property_id
      | ref_map -> entity_id_of ref_map = Some property_id) (W.elems refs)

(* Share one pull across controls mounted in the same turn. Drop the batch
   before issuing the request so a settings change always gets a fresh read. *)
let checkbox_block =
  let batches = Hashtbl.create 1 in
  let selector = W.String
    "[:db/id {:logseq.property/checkbox-display-properties [:db/id]} {:block/tags [:db/id {:logseq.property/checkbox-display-properties [:db/id]} {:logseq.property/choice-exclusions [:db/id]}]}]" in
  fun uuid ->
    let graph = repo () in
    let ids, result =
      match Hashtbl.find_opt batches graph with
      | Some batch -> batch
      | None ->
          let ids = Hashtbl.create 16 in
          let result =
            let* () = Js.Promise.make (fun ~resolve ~reject:_ ->
              ignore (Ui_services.timers_timeout (fun ready -> resolve ready [@u]) 0)) in
            Hashtbl.remove batches graph;
            let keys = List.of_seq (Hashtbl.to_seq_keys ids) in
            let* rows = invoke "pull-many" [graph; selector; W.Array (List.map uuid_ref keys)] in
            (* A closed graph has no connection and returns nil. *)
            if rows <> W.Nil then List.iter2 (Hashtbl.replace ids) keys (W.elems rows);
            Js.Promise.resolve () in
          Hashtbl.add batches graph (ids, result);
          ids, result in
    Hashtbl.replace ids uuid W.Nil;
    let* () = result in
    Js.Promise.resolve (Hashtbl.find ids uuid)

let choice_checkbox_scope block_uuid property_id =
  let* block = checkbox_block block_uuid in
  let tags = Option.fold ~none:[] ~some:W.elems (getf block "block/tags") in
  if not (List.exists (fun owner -> displays_checkbox owner property_id) (block :: tags)) then
    Js.Promise.resolve None
  else
    let exclusions = List.concat_map (fun tag ->
      Option.fold ~none:[] ~some:W.elems (getf tag "logseq.property/choice-exclusions")) tags in
    Js.Promise.resolve (Some (List.filter_map entity_id_of (block :: tags), List.filter_map entity_id_of exclusions))

(* Journal pages arrive in separate batches. Share identical definitions
   across them, but always use the incoming data when a definition changes. *)
let shared_definition =
  let definitions = Hashtbl.create 32 in
  let owner = ref None in
  fun ident property ->
    let repo = (Runtime.model ()).Model.repo in
    if repo <> !owner then begin
      Hashtbl.clear definitions;
      owner := repo
    end;
    match Hashtbl.find_opt definitions ident with
    | Some previous when previous = property -> previous
    | _ ->
        if Hashtbl.length definitions >= 256 then Hashtbl.clear definitions;
        Hashtbl.replace definitions ident property;
        property

let unpack_property_areas wire =
  let fields key value =
    match W.get value key with
    | Some (W.Map fields) -> fields
    | _ -> invalid_arg ("Missing property area " ^ key)
  in
  let props = Hashtbl.create 32 in
  List.iter (fun (ident, property) -> Hashtbl.replace props ident (shared_definition ident property))
    (fields "properties" wire);
  let property ident =
    match Hashtbl.find_opt props ident with
    | Some property -> property
    | None -> invalid_arg "Missing property area definition"
  in
  let rows = function
    | W.Array rows ->
        W.Array (List.map (function
          | W.Map fields -> W.Map (List.map (function
              | W.Keyword "property", ident -> W.Keyword "property", property ident
              | field -> field) fields)
          | _ -> invalid_arg "Invalid property area row") rows)
    | _ -> invalid_arg "Invalid property area rows"
  in
  let positioned = function
    | W.Array idents -> W.Array (List.map property idents)
    | _ -> invalid_arg "Invalid positioned property area"
  in
  List.map
    (function
      | W.Uuid uuid, W.Map area ->
          uuid, W.Map (List.map (function
            | (W.Keyword "block.temp/positioned-properties" as key), W.Map groups ->
                key, W.Map (List.map (fun (position, group) -> position, positioned group) groups)
            | (W.Keyword "block.temp/display-properties" as key), W.Map groups ->
                key, W.Map (List.map (fun (section, group) -> section, rows group) groups)
            | field -> field) area)
      | _ -> invalid_arg "Invalid block property area")
    (fields "areas" wire)

let show_task_history () =
  W.get (Runtime.model ()).Model.graph_config "ui/show-task-history?" = Some (W.Bool true)

(* Both route priming and mounted rows use the same compact reply. Each
   distinct property definition travels only once per batch. *)
let render_data_batch ~show_hidden_for uuids : (string * W.t) list Js.Promise.t =
  match uuids with
  | [] -> Js.Promise.resolve []
  | _ ->
      let include_task_history = show_task_history () in
      let hide_empty = hide_empty_option () in
      (try
         (let* w =
            invoke "get-block-property-areas"
              [ repo ()
              ; W.Array
                  (List.map
                     (fun u ->
                       W.Map
                         [ (W.String "id", W.Uuid u)
                         ; ( W.String "opts"
                           , W.Map
                               [ ( W.Keyword "show-empty-and-hidden-properties?"
                                 , W.Bool (show_hidden_for u) )
                               ; hide_empty
                               ; ( W.Keyword "include-task-spent-time?"
                                 , W.Bool include_task_history ) ]
                           ) ])
                     (List.sort_uniq String.compare uuids))
              ]
          in
          Js.Promise.resolve (unpack_property_areas w))
         |> Js.Promise.catch (fun e ->
                Ui_services.log_error ("render-data batch failed", e);
                Js.Promise.resolve [])
       with exn ->
         Ui_services.log_error_message "[properties] render-data batch failed";
         ignore exn;
         Js.Promise.resolve [])

(* Each reply is keyed by UUID. Keep requests with different visibility
   settings separate, even when a toggle occurs within the same task. *)
let rd_pending : (string * bool * (W.t -> unit)) list ref = ref []

let flush_render_data () =
  let pending = !rd_pending in
  rd_pending := [];
  let fetch show_hidden requests =
    match requests with
    | [] -> ()
    | _ ->
        let uuids = List.map (fun (uuid, _, _) -> uuid) requests in
        ignore (
          let* rows = render_data_batch ~show_hidden_for:(fun _ -> show_hidden) uuids in
          let results = Hashtbl.of_seq (List.to_seq rows) in
          List.iter (fun (uuid, _, resolve) ->
            resolve (Option.value (Hashtbl.find_opt results uuid) ~default:W.Nil))
            requests;
          Js.Promise.resolve ())
  in
  let expanded, normal = List.partition (fun (_, hidden, _) -> hidden) (List.rev pending) in
  fetch false normal;
  fetch true expanded

let block_render_data ~show_hidden uuid =
  Js.Promise.make (fun ~resolve ~reject:_ ->
      let schedule = !rd_pending = [] in
      rd_pending := (uuid, show_hidden, (fun w -> resolve w [@u])) :: !rd_pending;
      if schedule then ignore (Ui_services.timers_timeout flush_render_data 0))

(* ---------- ops ---------- *)

let apply = Sdk_util.apply_op ~origin:User_edit

let set_block_property ~block_uuid ~ident ~value =
  apply "set-block-property"
    [ W.Uuid block_uuid; W.Keyword ident; value ]

let remove_block_property ~block_uuid ~ident =
  apply "remove-block-property" [ W.Uuid block_uuid; W.Keyword ident ]

let delete_property_value ~block_uuid ~ident ~value =
  apply "delete-property-value"
    [ W.Uuid block_uuid; W.Keyword ident; value ]

let uuid_list uuids = W.List (List.map (fun u -> W.Uuid u) uuids)

(* cljs batch ops for multi-block selection *)
let batch_remove_property ~block_uuids ~ident =
  if ident = "logseq.property.class/extends" then
    (* Removing a parent resets Extends to Root. The generic batch
       operation rejects required properties. *)
    Sdk_util.apply_ops_for_repo ~origin:User_edit (Runtime.repo ())
      (List.map (fun uuid ->
        W.Array [W.Keyword "remove-block-property"; W.Array [W.Uuid uuid; W.Keyword ident]])
        block_uuids) (W.Map [])
  else apply "batch-remove-property" [ uuid_list block_uuids; W.Keyword ident ]

let batch_set_property ~block_uuids ~ident ~value =
  apply "batch-set-property"
    [ uuid_list block_uuids; W.Keyword ident; value; W.Map [] ]

let select_property_value ~block_uuids ~ident ~id =
  apply "batch-set-property"
    [ uuid_list block_uuids; W.Keyword ident; W.Int id;
      W.Map [W.Keyword "entity-id?", W.Bool true] ]

let add_number_value ~block_uuids ~ident ~number =
  apply "batch-set-property"
    [ uuid_list block_uuids; W.Keyword ident; W.Float number;
      W.Map [W.Keyword "entity-id?", W.Bool false] ]

let batch_delete_property_value ~block_uuids ~ident ~value =
  apply "batch-delete-property-value"
    [ uuid_list block_uuids; W.Keyword ident; value ]

let upsert_property ?ident ~schema ~property_name () =
  apply "upsert-property"
    [ (match ident with Some i -> W.Keyword i | None -> W.Nil)
    ; schema
    ; W.Map [ (W.Keyword "property-name", W.String property_name) ]
    ]

let upsert_property_no_name ?ident ~schema () =
  apply "upsert-property"
    [ (match ident with Some i -> W.Keyword i | None -> W.Nil)
    ; schema
    ; W.Map []
    ]

let create_property_text_block ~block_uuid ~ident ~title ?new_block_id () =
  let opts =
    W.Map
      ([ (W.Keyword "set-block-property?", W.Bool true) ]
       @
       match new_block_id with
       | Some id -> [ (W.Keyword "new-block-id", W.Uuid id) ]
       | None -> [])
  in
  apply "create-property-text-block"
    [ W.Uuid block_uuid; W.Keyword ident; W.String title; opts ]

let class_add_property ~class_uuid ~ident =
  apply "class-add-property" [ W.Uuid class_uuid; W.Keyword ident ]

let class_remove_property ~class_uuid ~ident =
  apply "class-remove-property" [ W.Uuid class_uuid; W.Keyword ident ]

let upsert_closed_value ~ident ?choice_id ~value ?icon ?description
    ?scoped_class_id () =
  let kv acc k v = (W.Keyword k, v) :: acc in
  let opts =
    []
    |> (fun acc ->
         match choice_id with
         | Some id -> kv acc "id" (W.Uuid id)
         | None -> acc)
    |> (fun acc -> kv acc "value" (W.String value))
    |> (fun acc -> Option.fold ~none:acc ~some:(kv acc "icon") icon)
    |> (fun acc ->
         match description with
         | Some d -> kv acc "description" (W.String d)
         | None -> acc)
    |> fun acc ->
       match scoped_class_id with
       | Some id -> kv acc "scoped-class-id" (W.Int id)
       | None -> acc
  in
  apply "upsert-closed-value" [ W.Keyword ident; W.Map opts ]

let delete_closed_value ~ident ~choice_uuid =
  apply "delete-closed-value" [ W.Keyword ident; W.Uuid choice_uuid ]

let add_existing_to_closed_values ~ident values =
  apply "add-existing-values-to-closed-values"
    [ W.Keyword ident; W.List (List.map (fun v -> W.String v) values) ]

let transact tx =
  apply "transact" [ W.List tx; W.Map [] ]

(* property text values save through the same wrap-parse-block path as
   block titles so [[refs]]/#tags inside them materialize entities *)
let save_block ~uuid ~title =
  let* p = Title_refs.parse (String.trim title) in
  apply "save-block"
    [ W.Map
        ([ (W.String "block/uuid", W.Uuid uuid)
         ; (W.String "block/title", W.String p.Title_refs.title) ]
        @ Title_refs.kvs_of_parsed p)
    ; W.Map []
    ]

let set_choice_scope ~choice_id ~class_id ~add =
  transact
    [ W.List
        [ W.Keyword (if add then "db/add" else "db/retract")
        ; W.Int choice_id
        ; W.Keyword "logseq.property/choice-classes"
        ; W.Int class_id
        ]
    ]

let reorder_display_property ~block_id ~active_ident ~over_ident ~direction
    ~property_idents =
  invoke "reorder-display-property"
    [ repo ()
    ; W.Map
        [ (W.Keyword "block-id", W.Int block_id)
        ; (W.Keyword "active-ident", W.Keyword active_ident)
        ; (W.Keyword "over-ident", W.Keyword over_ident)
        ; (W.Keyword "direction", W.String direction)
        ; ( W.Keyword "property-idents"
          , W.List (List.map (fun i -> W.Keyword i) property_idents) )
        ]
    ]

let create_page title =
  apply "create-page" [ W.String title; W.Map [] ]

let resolve_journal_day day =
  let origin_repo = Runtime.repo () in
  let read () =
    invoke "get-journal-page-by-day" [ W.String origin_repo; W.Int day ]
  in
  let* page = read () in
  let* page =
    match page with
    | W.Nil ->
        let title = Dates.journal_title_ymd
          ~y:(day / 10000) ~m:(day mod 10000 / 100) ~d:(day mod 100) in
        let* _ = Sdk_util.apply_op_for_repo ~origin:Maintenance origin_repo "create-page"
          [ W.String title; W.Map [] ] in
        read ()
    | _ -> Js.Promise.resolve page
  in
  Js.Promise.resolve (Option.get (entity_id_of page))

let create_class title =
  apply "create-page"
    [ W.String title; W.Map [ (W.Keyword "class?", W.Bool true) ] ]

(* the create-page op result is [title, uuid] — no db/id *)
let create_result_uuid res =
  match W.elems res with
  | [ _; W.Uuid u ] | [ _; W.String u ] -> Some u
  | _ -> None

let db_id_of_uuid uuid =
  let* w = invoke "get-case-page" [ repo (); W.Uuid uuid ] in
  Js.Promise.resolve (geti w "db/id")
