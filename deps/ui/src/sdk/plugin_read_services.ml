open Plugin_protocol

exception Rejected of error
type write_result = Defined of string | Applied | Inserted of string | Created_block of string
  | Created_blocks of string list | Page_identity of string | Created | Renamed

let check_wire value =
  let nodes = ref 0 in
  let bytes = ref 0 in
  let text value =
    let size = match text_bytes value with Ok n -> n | Error e -> raise (Rejected e) in
    bytes := !bytes + size;
    if size > max_string_bytes || !bytes > max_message_bytes then
      raise (Rejected Resource_limit)
  in
  let integer value =
    let number = Int64.to_float value in
    if number >= Int64.to_float Int64.max_int || Int64.of_float number <> value then
      raise (Rejected Unsupported)
  in
  let rec visit depth value =
    incr nodes;
    bytes := !bytes + 16;
    if !nodes > max_nodes || depth > max_depth || !bytes > max_message_bytes then
      raise (Rejected Resource_limit);
    match value with
    | Wire.Nil | Wire.Bool _ -> ()
    | Wire.Int value -> integer (Int64.of_int value)
    | Wire.Int64 value | Wire.Date_ms value -> integer value
    | Wire.Float value -> if not (Float.is_finite value) then raise (Rejected Unsupported)
    | Wire.String value | Wire.Keyword value | Wire.Symbol value
    | Wire.Uuid value | Wire.Uri value -> text value
    | Wire.Array values | Wire.List values | Wire.Set values ->
        List.iter (visit (depth + 1)) values
    | Wire.Map fields ->
        List.iter (fun (key, value) ->
          (match key with
           | Wire.String _ | Wire.Keyword _ | Wire.Symbol _ | Wire.Uuid _ -> ()
           | _ -> raise (Rejected Unsupported));
          visit (depth + 1) key;
          visit (depth + 1) value) fields
    | Wire.Binary _ | Wire.Big_decimal _ | Wire.Big_int _ | Wire.Tagged _ ->
        raise (Rejected Unsupported)
  in
  visit 0 value

let checked_json convert value =
  check_wire value;
  let json = convert value in
  match validate_value json with
  | Ok () -> json
  | Error error -> raise (Rejected error)

let property_prefix id = "plugin.property." ^ plugin_id_value id ^ "/"

let property_name id key =
  if String.contains key '/' then
    if String.starts_with ~prefix:":" key then String.sub key 1 (String.length key - 1)
    else key
  else property_prefix id ^ key

(* Built-in properties that are private/internal, schema-scoped
   (property/class/never view contexts), or managed by dedicated APIs
   (e.g. :block/tags via addBlockTag/removeBlockTag) cannot be mutated
   through generic block-property writes; mirrors sdk_write.ml's
   private_built_in check. *)
let private_or_schema_built_in_property prop =
  let flag k = Wire.get prop k = Some (Wire.Bool true) in
  if not (flag "logseq.property/built-in?") then false
  else if not (flag "logseq.property/public?") then true
  else
    match Wire.get prop "logseq.property/view-context", Wire.get prop "logseq.property/type" with
    | Some (Wire.Keyword ("property" | "class" | "never")), _ -> true
    | _, Some (Wire.Keyword ("class" | "property" | "entity" | "map" | "any" | "keyword")) -> true
    | _ -> false

(* Instance-level block property writes are allowed for:
   - this plugin's own properties under plugin.property.<id>/,
   - user-defined properties (non-built-in, outside plugin.property.), and
   - public instance-scoped built-in properties (e.g. :logseq.property/status,
     priority, scheduled, deadline, description).
   Other plugins' properties, private built-in properties, and schema-scoped
   built-in properties remain protected. *)
let writable_block_property id ident prop =
  if String.starts_with ~prefix:(property_prefix id) ident then true
  else if String.starts_with ~prefix:"plugin.property." ident then false
  else not (private_or_schema_built_in_property prop)

(* Built-in classes that are structural/private or hidden from nodes and cannot
   be attached or detached via generic block-tag mutations (mirrors
   logseq.db.frontend.class). *)
let private_built_in_tag cls =
  let built_in = Wire.get cls "logseq.property/built-in?" = Some (Wire.Bool true) in
  let hidden_from_node =
    Wire.get cls "logseq.property.class/hide-from-node" = Some (Wire.Bool true)
  in
  (built_in && hidden_from_node) ||
  match Wire.get cls "db/ident" with
  | Some (Wire.Keyword ident) | Some (Wire.String ident) ->
      List.mem ident
        [ "logseq.class/Root"; "logseq.class/Page"; "logseq.class/Property";
          "logseq.class/Tag"; "logseq.class/Asset"; "logseq.class/Journal";
          "logseq.class/Whiteboard"; "logseq.class/Pdf-annotation";
          "logseq.class/Comments"; "logseq.class/Comment" ]
  | _ -> false

let find_tag repo identity =
  let open Promise_ext in
  let lookup = Sdk_util.get_by_id_for_repo repo in
  let* value = match identity with
    | Uuid uuid -> lookup (Wire.Uuid uuid)
    | Entity_id eid -> lookup (Wire.Int eid)
    | Page_name name when String.contains name '/' ->
        lookup (Wire.kw (Sdk_util.trim_leading name))
    | Page_name name ->
        let* tags = Runtime.invoke2 "thread-api/get-tags-by-name"
          (Wire.String repo) (Wire.String name) in
        (match Wire.elems tags with
         | tag :: _ -> (match Sdk_util.block_uuid_of tag with
             | Some uuid -> lookup (Wire.Uuid uuid)
             | None -> Js.Promise.resolve Wire.Nil)
         | [] -> Js.Promise.resolve Wire.Nil) in
  Js.Promise.resolve (if Sdk_util.is_class_entity value then value else Wire.Nil)

let read_schema repo id request =
  let open Promise_ext in
  let graph = Wire.String repo in
  match request with
  | All_tags -> Runtime.invoke2 "thread-api/get-all-classes" graph
      (Wire.Map [Wire.kw "except-root-class?", Wire.Bool true])
  | All_properties -> Runtime.invoke2 "thread-api/get-all-properties" graph (Wire.Map [])
  | Tags_by_name name -> Runtime.invoke2 "thread-api/get-tags-by-name" graph (Wire.String name)
  | Find_tag tag -> find_tag repo tag
  | Find_property name ->
      let* prop = Sdk_util.get_by_id_for_repo repo (Wire.kw (property_name id name)) in
      Js.Promise.resolve (match prop, Wire.get prop "logseq.property/type" with
        | Wire.Map fields, Some kind -> Wire.Map ((Wire.kw "type", kind) :: fields)
        | _ -> Wire.Nil)
  | Tag_objects tag ->
      let* value = find_tag repo tag in
      match Wire.map_get_int value "db/id" with
      | Some eid -> Runtime.invoke2 "thread-api/get-class-objects" graph (Wire.Int eid)
      | None -> Js.Promise.resolve Wire.Nil

let property_schema_wire schema =
  let opt key f value = Option.map (fun v -> Wire.kw key, f v) value in
  Wire.Map (List.filter_map Fun.id [
    opt "logseq.property/type" Wire.kw schema.property_type;
    opt "db/cardinality" (fun card -> Wire.kw ("db.cardinality/" ^ card)) schema.cardinality;
    opt "logseq.property/hide?" (fun b -> Wire.Bool b) schema.hide;
    opt "logseq.property/public?" (fun b -> Wire.Bool b) schema.public])

let capture_editor_impl ?selected_override ?editing_transform ~id () =
  let snapshot = Runtime.model () in
  let generation = !(Runtime.load_gen) in
  let editing = Option.map (fun editor ->
    let physical = Editor_actions.live_buffer editor.Editor_state.uuid in
    editor, physical, Option.value ~default:physical
      (Option.bind editing_transform (fun transform -> transform physical)))
    (Editor_state.editing ()) in
  (* Command invocation can capture the user's selection before the host
     opens chrome whose focus side effects collapse it. The live selection
     still guards write coherence; the override is only the point-in-time
     selection exposed to reads. *)
  let live_selected = Editor_actions.selected_uuids () in
  let selected = Option.value ~default:live_selected selected_override in
  let selection_scope = Editor_state.selection_scope () in
  let today = Dates.today () in
  let editing_current () =
    match editing, Editor_state.editing () with
    | None, None -> true
    | Some (before, physical, _), Some after ->
        before.epoch == after.epoch && before.uuid = after.uuid
        && before.scope = after.scope && before.model == after.model
        && Editor_actions.live_buffer after.uuid = physical
    | _ -> false
  in
  (* Plugin "current page" reads follow the host's page-menu semantics:
     the journals home routes mean today's journal, not whichever page
     happened to be loaded before navigation. last_route_page remains the
     fallback for non-page routes reached from a page (notably surfaces
     opened while route state is settling), but using it on Home/Journals
     would report a stale page while the visible journal is right there. *)
  let context_page () =
    match snapshot.Model.route_page with
    | Some _ as page -> page
    | None ->
        (match snapshot.Model.route with
         | Model.Home | Model.Journals ->
             List.find_opt
               (fun (page : Model.page) ->
                 page.Model.page_journal_day = Some (Dates.today_journal_day ()))
               snapshot.Model.journals
         | _ -> !(Subs_state.last_route_page))
  in
  (* Two coherence levels. `coherent` is the strict invocation snapshot:
     route, editing state and selection all unchanged — required for
     writes, which reason about the editing surface (an insert relative
     to a block the user has since moved away from is a real hazard).
     `current` is graph-identity coherence only: same repo, graph not
     reloaded. Reads use `current` — they serve point-in-time answers
     like the original web API, and gating them on route/selection made
     every read fail during startup settling or ordinary navigation
     (observed on-device as activation dying with Stale_context for any
     plugin whose activation performs an async read). *)
  let coherent () =
    let model = Runtime.model () in
    model.Model.repo = snapshot.Model.repo
    && model.Model.route = snapshot.Model.route
    && model.Model.context_revision = snapshot.Model.context_revision
    && !(Runtime.load_gen) = generation
    && editing_current ()
    && Editor_state.selection_scope () = selection_scope
    && Editor_actions.selected_uuids () = live_selected
  in
  let current () =
    let model = Runtime.model () in
    model.Model.repo = snapshot.Model.repo
    && !(Runtime.load_gen) = generation
  in
  let immediate run =
    Ui_task.resolve
      (if not (current ()) then Error Stale_context
       else try run () with Rejected error -> Error error)
  in
  let await request convert =
    if not (current ()) then Ui_task.resolve (Error Stale_context)
    else Ui_task.create (fun ~resolve ~reject:_ ->
      ignore (Js.Promise.catch
        (fun _ -> resolve (Error Runtime_failure); Js.Promise.resolve ())
        (Js.Promise.then_
          (fun value ->
            let result =
              if not (current ()) then Error Stale_context
              else try convert value with Rejected error -> Error error
            in
            resolve result;
            Js.Promise.resolve ())
          (request ()))))
  in
  let context () =
    match editing with
    | None -> Ok None
    | Some (editor, _, exposed) ->
        Result.map Option.some
          (editing_context ~block_uuid:editor.uuid ~text:exposed)
  in
  let entity_result convert wire =
    match wire with
    | Wire.Nil -> Ok None
    | _ -> Result.map Option.some (entity (checked_json convert wire))
  in
  let lookup_with convert identity =
    match snapshot.Model.repo with
    | None -> immediate (fun () -> Ok None)
    | Some repo ->
        let key = match identity with
          | Entity_id value -> Js.Json.number (float_of_int value)
          | Uuid value | Page_name value -> Js.Json.string value
        in
        await (fun () -> Sdk_util.get_entity_json_for_repo repo key)
          (fun wire -> match wire with
            | Wire.Nil -> Ok None
            | _ -> Result.map Option.some (convert wire))
  in
  let lookup convert = lookup_with (fun wire -> entity (checked_json convert wire)) in
  let get_many repo ids =
    Promise_ext.(let* records = Sdk_util.get_many_for_repo repo
      (List.map (fun id -> Wire.Int id) ids) in
    Js.Promise.resolve (Wire.Array (List.map (function
      | Some record -> record
      | None -> invalid_arg "Missing block metadata") records)))
  in
  let sibling_block direction identity =
    let reference = match identity with
      | Entity_id value -> Some (Wire.Int value)
      | Uuid value -> Some (Wire.Array [Wire.kw "block/uuid"; Wire.Uuid value])
      | Page_name _ -> None in
    match reference, snapshot.Model.repo with
    | None, _ -> immediate (fun () -> Error Invalid_request)
    | Some _, None -> immediate (fun () -> Ok None)
    | Some key, Some repo ->
        let relation = match direction with
          | Previous_sibling -> "left"
          | Next_sibling -> "right" in
        await (fun () -> Runtime.invoke3 "thread-api/get-block-sibling"
          (Wire.String repo) key (Wire.kw relation))
          (entity_result Sdk_convert.json_of_wire)
  in
  let block_properties identity =
    match snapshot.Model.repo, identity with
    | _, Page_name _ -> immediate (fun () -> Error Invalid_request)
    | None, (Entity_id _ | Uuid _) -> immediate (fun () -> Ok Json.Null)
    | Some repo, (Entity_id _ | Uuid _) ->
        let key = match identity with
          | Entity_id value -> Js.Json.number (float_of_int value)
          | Uuid value -> Js.Json.string value
          | Page_name _ -> assert false in
        let source = await (fun () -> Sdk_util.get_entity_json_for_repo repo key)
          (fun wire -> match Wire.get wire "block/properties" with
            | Some (Wire.Map _ as props) ->
                check_wire props; Ok (Some (Wire.map_get_int wire "db/id", props))
            | _ -> Ok None) in
        Ui_task.bind source (function
          | Error error -> Ui_task.resolve (Error error)
          | Ok (Some (db_id, props)) ->
              await (fun () -> Sdk_util.all_block_properties_for_repo repo db_id props)
                (fun wire -> match wire with
                  | Wire.Map fields -> Ok (checked_json Sdk_convert.result_json_of_wire
                      (Sdk_util.readable_properties fields))
                  | _ -> Error Runtime_failure)
          | Ok None -> immediate (fun () -> Ok Json.Null))
  in
  let entities wire =
    let value = checked_json Sdk_convert.json_of_wire wire in
    match value with
    | Json.Array values ->
        Array.fold_right (fun value result ->
          Result.bind result (fun rest -> Result.map (fun entity -> entity :: rest) (entity value))) values (Ok [])
    | Json.Null -> Ok []
    | _ -> Error Runtime_failure in
  let page_blocks_tree identity =
    match snapshot.Model.repo with
    | None -> immediate (fun () -> Ok [])
    | Some repo ->
        let key = match identity with Entity_id id -> Wire.Int id
          | Uuid uuid -> Wire.Array [Wire.kw "block/uuid"; Wire.Uuid uuid]
          | Page_name name -> Wire.String name in
        await (fun () -> Runtime.invoke3 "thread-api/get-page-blocks-tree"
          (Wire.String repo) key (Wire.Map [])) entities in
  let block_children identity =
    match snapshot.Model.repo, identity with
    | _, Page_name _ -> immediate (fun () -> Error Invalid_request)
    | None, _ -> immediate (fun () -> Ok [])
    | Some repo, _ ->
        let key = match identity with Entity_id id -> Js.Json.number (float_of_int id)
          | Uuid uuid -> Js.Json.string uuid | Page_name _ -> assert false in
        let source = await (fun () -> Sdk_util.get_entity_json_for_repo repo key)
          (fun block -> Ok (Wire.map_get_int block "db/id")) in
        Ui_task.bind source (function
          | Error error -> Ui_task.resolve (Error error)
          | Ok None -> immediate (fun () -> Ok [])
          | Ok (Some id) ->
              let ids = await (fun () -> Runtime.invoke2 "thread-api/q" (Wire.String repo)
                (Wire.Array [Wire.String "[:find [?e ...] :in $ ?parent :where [?e :block/parent ?parent] (not [?e :logseq.property/created-from-property]) (not [?e :block/closed-value-property]) (not [?e :logseq.property/deleted-at])]";
                Wire.Int id]))
                (fun wire -> check_wire wire; Ok (Wire.elems wire)) in
              Ui_task.bind ids (function
                | Error error -> Ui_task.resolve (Error error)
                | Ok ids -> await (fun () ->
                    let open Promise_ext in
                    let* blocks = Sdk_util.get_many_for_repo repo ids in
                    let blocks = List.map (function Some block -> block | None -> raise (Rejected Runtime_failure)) blocks in
                    let order block = match Wire.map_get_string block "block/order" with
                      | Some order -> order | None -> raise (Rejected Runtime_failure) in
                    Js.Promise.resolve (Wire.Array (List.sort (fun a b -> String.compare (order a) (order b)) blocks))) entities)) in
  let apply ~check mutation =
    let cancelled = ref false in
    let failure = ref Runtime_failure in
    let stop error = failure := error; raise (Rejected error) in
    let guard () =
      if !cancelled then stop Cancelled;
      (match check () with Ok () -> () | Error error -> stop error);
      if not (coherent ()) then stop Stale_context in
    let run () =
      let open Promise_ext in
      guard ();
      let repo = match snapshot.Model.repo with Some repo -> repo | None -> stop Invalid_request in
      let get identity =
        let key = match identity with
          | Entity_id value -> Js.Json.number (float_of_int value)
          | Uuid value | Page_name value -> Js.Json.string value in
        let* block = Sdk_util.get_entity_json_for_repo repo key in
        guard ();
        let uuid = match Sdk_util.block_uuid_of block with Some uuid -> uuid | None -> stop Invalid_request in
        Js.Promise.resolve (block, uuid) in
      let parents uuid =
        let* value = Runtime.invoke3 "thread-api/get-block-parents" (Wire.String repo)
          (Wire.Array [Wire.kw "block/uuid"; Wire.Uuid uuid]) (Wire.Int max_nodes) in
        guard ();
        let chain = List.filter_map Sdk_util.block_uuid_of (Wire.elems value) in
        if List.length chain >= max_nodes then stop Resource_limit;
        check_wire (Wire.Array (List.map (fun uuid -> Wire.Uuid uuid) chain));
        Js.Promise.resolve chain in
      let protect uuid =
        if Option.bind snapshot.Model.route_page (fun page -> page.Model.page_uuid) = Some uuid
        then stop Unsupported;
        match editing with
        | None -> Js.Promise.resolve ()
        | Some (editor, _, _) ->
            if editor.Editor_state.uuid = uuid then stop Unsupported;
            let* chain = parents editor.uuid in
            if List.mem uuid chain then stop Unsupported;
            Js.Promise.resolve () in
      let ensure_mutable_target block =
        if Wire.get block "logseq.property/type" <> None
          || Wire.get block "logseq.property/built-in?" = Some (Wire.Bool true)
        then stop Permission_denied in
      let property_value = function
        | Text_value text -> Wire.String text, "default"
        | Number_value number -> Wire.Float number, "number"
        | Checkbox_value flag -> Wire.Bool flag, "checkbox" in
      let property_ident key =
        property_prefix id ^ property_key_value key in
      let resolve_property_ref key =
        property_name id (property_ref_value key) in
      let property_plan requests =
        let expected = Hashtbl.create max_calls in
        let keys = ref [] and count = ref 0 in
        List.iter (fun (_, changes) -> List.iter (fun (key, value) ->
          incr count;
          if !count > max_calls then stop Resource_limit;
          let ident = resolve_property_ref key in
          let kind = Option.map (fun value -> snd (property_value value)) value in
          match Hashtbl.find_opt expected ident with
          | None -> Hashtbl.add expected ident kind; keys := (key, ident) :: !keys
          | Some (Some previous) ->
              if Option.fold ~none:false ~some:((<>) previous) kind then stop Unsupported
          | Some None -> Hashtbl.replace expected ident kind) changes) requests;
        let keys = List.rev !keys in
        let* existing = Sdk_util.get_many_for_repo repo (List.map (fun (_, ident) -> Wire.kw ident) keys) in
        guard ();
        if List.length existing <> List.length keys then stop Runtime_failure;
        let schemas = Hashtbl.create (List.length keys) in
        let definitions = List.filter_map (fun ((key, ident), existing) ->
          Hashtbl.add schemas ident existing;
          let owned = String.starts_with ~prefix:(property_prefix id) ident in
          match Hashtbl.find expected ident, existing with
          | _, None when not owned -> stop Invalid_request
          | _, Some prop when not owned && Wire.get prop "logseq.property/type" = None ->
              stop Invalid_request
          | _, Some prop when not (writable_block_property id ident prop) ->
              stop Permission_denied
          | None, _ -> None
          | Some property_type, None ->
              let prefix = property_prefix id in
              let plen = String.length prefix in
              let local_name =
                if String.starts_with ~prefix ident then
                  String.sub ident plen (String.length ident - plen)
                else property_ref_value key in
              (match property_key local_name with
               | Ok _ -> ()
               | Error error -> stop error);
              Some (Wire.Array [Wire.kw "upsert-property";
                Wire.Array [Wire.kw ident;
                  Wire.Map [Wire.kw "logseq.property/type", Wire.kw property_type;
                    Wire.kw "db/cardinality", Wire.kw "db.cardinality/one"];
                  Wire.Map [Wire.kw "property-name", Wire.String local_name]]])
          | Some property_type, Some property ->
              let compatible = match property_type, Wire.get property "logseq.property/type" with
                | "default", Some (Wire.Keyword ("string" | "url" | "json")) -> true
                | "number", Some (Wire.Keyword "datetime") -> true
                | _, declared -> declared = Some (Wire.kw property_type) in
              let many = Wire.get property "db/cardinality" = Some (Wire.kw "db.cardinality/many") in
              if not compatible || many then stop Unsupported;
              None) (List.combine keys existing) in
        let assignments = List.concat_map (fun (uuid, changes) ->
          List.filter_map (fun (key, value) ->
            let ident = resolve_property_ref key in
            match value with
            | None when Hashtbl.find schemas ident = None -> None
            | None -> Some (Wire.Array [Wire.kw "remove-block-property";
                Wire.Array [Wire.Uuid uuid; Wire.kw ident]])
            | Some value -> Some (Wire.Array [Wire.kw "set-block-property";
                Wire.Array [Wire.Uuid uuid; Wire.kw ident; fst (property_value value)]])) changes) requests in
        Js.Promise.resolve (definitions, assignments) in
      let property_ops uuid changes =
        let* definitions, assignments = property_plan [uuid, changes] in
        Js.Promise.resolve (definitions @ assignments) in
      let insertion_target identity position =
        let* block, uuid = get identity in
        (match position with
         | Before | After when Option.is_some (Wire.get block "block/name") -> stop Invalid_request
         | First_child | Last_child | Before | After -> ());
        let sibling direction = Runtime.invoke3 "thread-api/get-block-sibling"
          (Wire.String repo) (Wire.Array [Wire.kw "block/uuid"; Wire.Uuid uuid]) (Wire.kw direction) in
        let* target = match position with
          | After -> Js.Promise.resolve (uuid, true)
          | First_child -> Js.Promise.resolve (uuid, false)
          | Last_child ->
              let* last = sibling "last-child" in
              Js.Promise.resolve (match Sdk_util.block_uuid_of last with
                | Some target -> target, true | None -> uuid, false)
          | Before ->
              let* left = sibling "left" in
              (match Sdk_util.block_uuid_of left with
               | Some target -> Js.Promise.resolve (target, true)
               | None ->
                   let* parent = Runtime.invoke2 "thread-api/get-block-parent"
                     (Wire.String repo) (Wire.Uuid uuid) in
                   match Sdk_util.block_uuid_of parent with
                   | Some target -> Js.Promise.resolve (target, false)
                   | None -> stop Invalid_request) in
        guard ();
        Js.Promise.resolve target in
      let fresh_uuid custom =
        let uuid = match custom with Some uuid -> uuid | None -> Ui_services.env_random_uuid () in
        (match editing_context ~block_uuid:uuid ~text:"" with Ok _ -> () | Error _ -> stop Runtime_failure);
        let* existing = Sdk_util.get_entity_for_repo repo uuid in
        guard ();
        if existing <> Wire.Nil then stop (match custom with Some _ -> Invalid_request | None -> Runtime_failure);
        Js.Promise.resolve uuid in
      let plain_insertion_target target sibling =
        let* block, _ = get (Uuid target) in
        let id block = match Wire.map_get_int block "db/id" with
          | Some id -> Wire.Int id | None -> stop Runtime_failure in
        let* parent = if sibling then Runtime.invoke2 "thread-api/get-block-parent"
          (Wire.String repo) (Wire.Uuid target) else Js.Promise.resolve Wire.Nil in
        guard ();
        let candidates = id block :: (if parent = Wire.Nil then [] else [id parent]) in
        let* forbidden = Runtime.invoke2 "thread-api/q" (Wire.String repo) (Wire.Array [
          Wire.String "[:find [?target ...] :in $ [?target ...] :where (or-join [?target] [?target :logseq.property/created-from-property] [?target :block/closed-value-property] (and [?target :block/parent ?parent] [?parent :logseq.property/default-value ?target]))]";
          Wire.Array candidates]) in
        guard ();
        match forbidden with
        | Wire.Array [] | Wire.List [] | Wire.Set [] -> Js.Promise.resolve ()
        | Wire.Array _ | Wire.List _ | Wire.Set _ -> stop Unsupported
        | _ -> stop Runtime_failure in
      let parse_title = Title_refs.parser ~origin_repo:repo () in
      let parse_block uuid parent text =
        let* parsed = parse_title text in
        guard ();
        Js.Promise.resolve (Wire.Map (
          [Wire.kw "block/title", Wire.String parsed.Title_refs.title;
           Wire.kw "block/uuid", Wire.Uuid uuid] @
          (match parent with None -> [] | Some parent ->
            [Wire.kw "block/parent", Wire.Array [Wire.kw "block/uuid"; Wire.Uuid parent]]) @
          Title_refs.kvs_of_parsed parsed)) in
      let insert_op ?(ordered = true) target sibling blocks = Wire.Array [Wire.kw "insert-blocks";
        Wire.Array [Wire.Array blocks; Wire.Uuid target; Wire.Map [
          Wire.kw "sibling?", Wire.Bool sibling; Wire.kw "keep-uuid?", Wire.Bool true;
          Wire.kw "replace-empty-target?", Wire.Bool false;
          Wire.kw "ordered-list?", Wire.Bool ordered;
          Wire.kw "outliner-op", Wire.kw "insert-blocks"]]] in
      let single_insert ?(plain = false) identity text options =
        let* target, sibling = insertion_target identity (insertion_position options) in
        let* () = if plain then plain_insertion_target target sibling else Js.Promise.resolve () in
        let* uuid = fresh_uuid (custom_uuid options) in
        let* block = parse_block uuid None text in
        Js.Promise.resolve (uuid, insert_op ~ordered:(auto_ordered_list options) target sibling [block]) in
      let created_plan target sibling nodes =
        let* definitions, assignments = property_plan (List.map (fun (uuid, _, properties) ->
          uuid, List.map (fun (key, value) -> key, Some value) (property_set_entries properties)) nodes) in
        let receipts = List.map (fun (uuid, _, _) -> uuid) nodes in
        (match validate_value (reply_value (Blocks_created receipts)) with
         | Ok () -> () | Error error -> stop error);
        let ops = match nodes with [] -> [] | _ -> definitions @
          (insert_op target sibling (List.map (fun (_, block, _) -> block) nodes) :: assignments) in
        Js.Promise.resolve (ops, receipts) in
      let page_reply uuid =
        let* wire = Sdk_util.get_entity_for_repo repo uuid in
        guard ();
        match Wire.map_get_int wire "db/id", Sdk_util.block_uuid_of wire,
              Wire.map_get_string wire "block/name" with
        | Some id, Some uuid, Some name ->
            (match entity (Json.Object ["id", Json.Number (float_of_int id);
                "uuid", Json.String uuid; "name", Json.String name]) with
             | Ok value -> Js.Promise.resolve (Page (Some value))
             | Error error -> stop error)
        | _ -> stop Runtime_failure in
      let op name args = Wire.Array [Wire.kw name; Wire.Array args] in
      let apply_one name args = Js.Promise.resolve ([op name args], Applied) in
      let require = function Some x -> x | None -> stop Invalid_request in
      let eid block = require (Wire.map_get_int block "db/id") in
      let uuid block = require (Sdk_util.block_uuid_of block) in
      let tag identity =
        let* block = find_tag repo identity in
        guard ();
        if block = Wire.Nil then stop Invalid_request;
        Js.Promise.resolve block in
      let property identity =
        let* block = match identity with
          | Page_name key -> Sdk_util.get_by_id_for_repo repo (Wire.kw (property_name id key))
          | _ -> let* block, _ = get identity in Js.Promise.resolve block in
        guard ();
        if Wire.get block "logseq.property/type" = None then stop Invalid_request;
        let ident = match Wire.get block "db/ident" with
          | Some (Wire.Keyword key) -> key
          | _ -> stop Invalid_request in
        if not (String.starts_with ~prefix:(property_prefix id) ident) then stop Permission_denied;
        Js.Promise.resolve (block, ident) in
      let writable_property key =
        let* block = Sdk_util.get_by_id_for_repo repo (Wire.kw (resolve_property_ref key)) in
        guard ();
        if Wire.get block "logseq.property/type" = None then stop Invalid_request;
        let ident = match Wire.get block "db/ident" with
          | Some (Wire.Keyword key) -> key
          | _ -> stop Invalid_request in
        if not (writable_block_property id ident block) then stop Permission_denied;
        Js.Promise.resolve (block, ident) in
      let editable_tag identity =
        let* block = tag identity in
        if Wire.get block "logseq.property/built-in?" = Some (Wire.Bool true)
        then stop Unsupported;
        Js.Promise.resolve (Wire.Uuid (uuid block)) in
      let relation add target attr value =
        apply_one (if add then "set-block-property" else "delete-property-value")
          [target; Wire.kw attr; Wire.Int value] in
      let* ops, inserted = match mutation with
        | Create_tag (name, custom, properties) ->
            let* existing = find_tag repo (Page_name name) in
            guard ();
            let* tag_uuid, create_ops =
              if existing <> Wire.Nil then
                let tag_uuid = uuid existing in
                (* Reusing a tag must not become a way around addTagProperty's
                   built-in protection when this call also links properties. *)
                let* () =
                  if properties = [] then Js.Promise.resolve ()
                  else
                    let* _ = editable_tag (Uuid tag_uuid) in
                    Js.Promise.resolve () in
                Js.Promise.resolve (tag_uuid, [])
              else
                let* fresh = fresh_uuid custom in
                let options = Wire.Map [
                  Wire.kw "class?", Wire.Bool true;
                  Wire.kw "uuid", Wire.Uuid fresh;
                  Wire.kw "class-ident-namespace", Wire.kw ("plugin.class." ^ plugin_id_value id)] in
                Js.Promise.resolve (fresh, [op "create-page" [Wire.String name; options]]) in
            (* tagProperties are applied in the same request: definitions for
               missing properties, then the class-property links; no per-property
               plugin <-> host round trips. *)
            let* property_ops =
              match properties with
              | [] -> Js.Promise.resolve []
              | _ ->
                  let idents = List.map (fun (key, _) -> property_ident key) properties in
                  let* existing_props =
                    Sdk_util.get_many_for_repo repo (List.map (fun ident -> Wire.kw ident) idents)
                  in
                  guard ();
                  if List.length existing_props <> List.length properties then
                    stop Runtime_failure;
                  let definitions =
                    List.filter_map (fun ((key, schema), existing) ->
                      match existing with
                      | Some _ -> None
                      | None -> Some (op "upsert-property" [
                          Wire.kw (property_ident key);
                          property_schema_wire schema;
                          Wire.Map [] ]))
                      (List.combine properties existing_props) in
                  let relations =
                    List.map (fun (key, _) ->
                      op "class-add-property" [Wire.Uuid tag_uuid; Wire.kw (property_ident key)])
                      properties in
                  Js.Promise.resolve (definitions @ relations) in
            Js.Promise.resolve (create_ops @ property_ops, Inserted tag_uuid)
        | Block_tag (target, identity, add) ->
            let* block, block_uuid = get target in
            let* cls = tag identity in
            if private_built_in_tag cls then stop Unsupported;
            let tid = eid cls in
            let* () = if not add then Js.Promise.resolve () else
              let* verdict = Runtime.invoke3 "thread-api/validate-block-tag"
                (Wire.String repo) (Wire.Int (eid block)) (Wire.Int tid) in
              if Wire.get verdict "valid?" <> Some (Wire.Bool true) then stop Invalid_request;
              Js.Promise.resolve () in
            relation add (Wire.Uuid block_uuid) "block/tags" tid
        | Tag_extends (child, parent, add) ->
            let* target = editable_tag child in
            let* parent = tag parent in
            relation add target "logseq.property.class/extends" (eid parent)
        | Tag_property (identity, key, add) ->
            let* target = editable_tag identity in
            let* _, ident = property key in
            apply_one (if add then "class-add-property" else "class-remove-property")
              [target; Wire.kw ident]
        | Property_classes (key, classes) ->
            let* prop, _ = property key in
            let rec resolve acc = function
              | [] -> Js.Promise.resolve (List.rev acc)
              | identity :: rest ->
                  let* cls = tag identity in resolve (Wire.Int (eid cls) :: acc) rest in
            let* ids = resolve [] classes in
            apply_one "set-block-property" [Wire.Uuid (uuid prop);
              Wire.kw "logseq.property/classes"; Wire.Array ids]
        | Property_choices (key, choices) ->
            let* _, ident = property key in
            let rec resolve acc = function
              | [] -> Js.Promise.resolve (List.rev acc)
              | identity :: rest ->
                  let* _, uuid = get identity in resolve (Wire.Uuid uuid :: acc) rest in
            let* ids = resolve [] choices in
            apply_one "add-existing-values-to-closed-values" [Wire.kw ident; Wire.Array ids]
        | Define_property (key, schema, title) ->
            let ident = property_ident key in
            (* The worker supplies defaults for new properties and preserves
               omitted attributes on updates. *)
            let options = Wire.Map (match title with
              | Some name -> [Wire.kw "property-name", Wire.String name]
              | None -> []) in
            Js.Promise.resolve ([op "upsert-property"
              [Wire.kw ident; property_schema_wire schema; options]], Defined ident)
        | Assign_property {target; key; values; reset; entity_id} ->
            let* block, block_uuid = get target in
            ensure_mutable_target block;
            let* prop, ident = writable_property key in
            let many = Wire.get prop "db/cardinality" = Some (Wire.kw "db.cardinality/many") in
            if not many && List.length values <> 1 then stop Invalid_request;
            let convert value = match Wire.get prop "logseq.property/type", value with
              | Some (Wire.Keyword ("node" | "date" | "asset" | "page")), Number_value n
                  when entity_id && Float.floor n = n && n > 0. && n <= 2147483647. ->
                    Wire.Int (int_of_float n)
              | _, _ when entity_id -> stop Invalid_request
              | Some (Wire.Keyword ("default" | "string" | "url" | "json")), Text_value _
              | Some (Wire.Keyword ("number" | "datetime")), Number_value _
              | Some (Wire.Keyword "checkbox"), Checkbox_value _ -> fst (property_value value)
              | _ -> stop Unsupported in
            let args = [Wire.Uuid block_uuid; Wire.kw ident] in
            let assignments = List.map (fun value ->
              op "set-block-property" (args @ [convert value])) values in
            let operations = if reset && many then
                op "remove-block-property" args :: assignments
              else assignments in
            Js.Promise.resolve (operations, Applied)
        | Delete_property key ->
            let* prop, _ = property (Page_name (property_key_value key)) in
            let* () = protect (uuid prop) in
            apply_one "delete-page" [Wire.Uuid (uuid prop); Wire.Map []]
        | Insert_block (identity, text, options) ->
            let* uuid, op = single_insert identity text options in
            Js.Promise.resolve ([op], Inserted uuid)
        | Create_block_with_properties (identity, text, options, properties) ->
            let* uuid, op = single_insert ~plain:true identity text options in
            let* definitions, assignments = property_plan [uuid,
              List.map (fun (key, value) -> key, Some value) (property_set_entries properties)] in
            Js.Promise.resolve (definitions @ (op :: assignments), Created_block uuid)
        | Insert_batch_blocks (identity, roots, position) ->
            let* target, sibling = insertion_target identity position in
            let* () = plain_insertion_target target sibling in
            let allocated = Hashtbl.create max_calls in
            let count = ref 0 in
            let rec prepare parent result = function
              | [] -> Js.Promise.resolve result
              | node :: rest ->
                  incr count;
                  if !count > max_calls then stop Resource_limit;
                  let* uuid = fresh_uuid None in
                  if Hashtbl.mem allocated uuid then stop Runtime_failure;
                  Hashtbl.add allocated uuid ();
                  let* block = parse_block uuid parent (batch_content node) in
                  let* result = prepare (Some uuid) ((uuid, block, batch_properties node) :: result)
                    (batch_children node) in
                  prepare parent result rest in
            let* nodes = prepare None [] roots in
            let* ops, receipts = created_plan target sibling (List.rev nodes) in
            Js.Promise.resolve (ops, Created_blocks receipts)
        | Insert_page_block (identity, text, edge, properties) ->
            let* page, uuid = match identity with
              | Page_name name ->
                  let* page = Sdk_util.get_by_id_for_repo repo (Wire.String name) in
                  guard ();
                  let uuid = match Sdk_util.block_uuid_of page with Some uuid -> uuid | None -> stop Invalid_request in
                  Js.Promise.resolve (page, uuid)
              | Entity_id _ | Uuid _ -> get identity in
            if Option.is_none (Wire.get page "block/name") then stop Invalid_request;
            let position = match edge with Prepend -> First_child | Append -> Last_child in
            let* target, sibling = insertion_target (Uuid uuid) position in
            let* () = plain_insertion_target target sibling in
            let* uuid = fresh_uuid None in
            let* block = parse_block uuid None text in
            let* ops, _ = created_plan target sibling [uuid, block, properties] in
            Js.Promise.resolve (ops, Created_block uuid)
        | Patch_block_properties (identity, properties) ->
            let* block, uuid = get identity in
            ensure_mutable_target block;
            let* ops = property_ops uuid properties in
            Js.Promise.resolve (ops, Applied)
        | Update_block (identity, text, properties) ->
            let* block, uuid = get identity in
            if Option.fold ~none:false ~some:(fun editor -> editor.Editor_state.uuid = uuid)
                 (Editor_state.editing ()) || Option.is_some (Wire.get block "block/name")
            then stop Unsupported;
            ensure_mutable_target block;
            let* parsed = Title_refs.parse ~origin_repo:repo text in
            let* properties = property_ops uuid properties in
            Js.Promise.resolve (Wire.Array [Wire.kw "save-block"; Wire.Array [Wire.Map (
              [Wire.kw "block/uuid", Wire.Uuid uuid;
               Wire.kw "block/title", Wire.String parsed.Title_refs.title]
              @ Title_refs.kvs_of_parsed parsed); Wire.Map []]] :: properties, Applied)
        | Upsert_block_property (identity, key, value) ->
            let* block, uuid = get identity in
            ensure_mutable_target block;
            let* ops = property_ops uuid [key, Some value] in Js.Promise.resolve (ops, Applied)
        | Remove_block_property (identity, key) ->
            let* block, uuid = get identity in
            ensure_mutable_target block;
            let* ops = property_ops uuid [key, None] in Js.Promise.resolve (ops, Applied)
        | Remove_block identity ->
            let* block, uuid = get identity in
            if Option.is_some (Wire.get block "block/name") then stop Invalid_request;
            let* () = protect uuid in
            Js.Promise.resolve ([Wire.Array [Wire.kw "delete-blocks";
              Wire.Array [Wire.Array [Wire.Uuid uuid]; Wire.Map []]]], Applied)
        | Move_block (source, target, position) ->
            let* block, uuid = get source in
            let* destination, target_uuid = get target in
            if Option.is_some (Wire.get block "block/name") || uuid = target_uuid then stop Invalid_request;
            let* () = protect uuid in
            let* chain = parents target_uuid in
            if List.mem uuid chain then stop Invalid_request;
            if position <> Move_into && Option.is_some (Wire.get destination "block/name") then stop Invalid_request;
            let* target_uuid, sibling = match position with
              | Move_after -> Js.Promise.resolve (target_uuid, true)
              | Move_into -> Js.Promise.resolve (target_uuid, false)
              | Move_before ->
                  let* left = Runtime.invoke3 "thread-api/get-block-sibling" (Wire.String repo)
                    (Wire.Array [Wire.kw "block/uuid"; Wire.Uuid target_uuid]) (Wire.kw "left") in
                  (match Sdk_util.block_uuid_of left with
                   | Some left -> Js.Promise.resolve (left, true)
                   | None -> let* parent = Runtime.invoke2 "thread-api/get-block-parent"
                       (Wire.String repo) (Wire.Uuid target_uuid) in
                       match Sdk_util.block_uuid_of parent with Some parent -> Js.Promise.resolve (parent, false)
                       | None -> stop Invalid_request) in
            let ops = if target_uuid = uuid then [] else [Wire.Array [Wire.kw "move-blocks";
              Wire.Array [Wire.Array [Wire.Uuid uuid]; Wire.Uuid target_uuid;
                Wire.Map [Wire.kw "sibling?", Wire.Bool sibling; Wire.kw "outliner-op", Wire.kw "move-blocks"]]]] in
            Js.Promise.resolve (ops, Applied)
        | Create_page (title, custom) ->
            let* existing = Sdk_util.get_entity_for_repo repo title in
            (match Sdk_util.block_uuid_of existing with
             | Some uuid -> if Option.is_none (Wire.get existing "block/name") then stop Invalid_request;
                 Js.Promise.resolve ([], Page_identity uuid)
             | None ->
                 let uuid = Option.value custom ~default:(Ui_services.env_random_uuid ()) in
                 let* existing = Sdk_util.get_entity_for_repo repo uuid in
                 if existing <> Wire.Nil then stop Invalid_request;
                 Js.Promise.resolve ([Wire.Array [Wire.kw "create-page"; Wire.Array [Wire.String title;
                   Wire.Map [Wire.kw "uuid", Wire.Uuid uuid; Wire.kw "split-namespace?", Wire.Bool true]]]], Created))
        | Rename_page (identity, title) ->
            let* block, uuid = get identity in
            if Option.is_none (Wire.get block "block/name") then stop Invalid_request;
            let* () = protect uuid in
            let* existing = Sdk_util.get_entity_for_repo repo title in
            (match Sdk_util.block_uuid_of existing with Some other when other <> uuid -> stop Invalid_request | _ -> ());
            Js.Promise.resolve ([Wire.Array [Wire.kw "rename-page"; Wire.Array [Wire.Uuid uuid; Wire.String title]]], Renamed)
        | Delete_page identity ->
            let* block, uuid = get identity in
            if Option.is_none (Wire.get block "block/name") then stop Invalid_request;
            let schema_page = match Wire.get block "block/tags" with
              | None -> false
              | Some tags -> List.exists (fun tag ->
                  match Wire.get tag "db/ident" with
                  | Some (Wire.Keyword name) | Some (Wire.String name) ->
                      name = "logseq.class/Tag" || name = "logseq.class/Property"
                  | _ -> false) (Wire.elems tags) in
            if schema_page || Option.is_some (Wire.get block "block/journal-day")
            then stop Unsupported;
            let* () = protect uuid in
            Js.Promise.resolve ([Wire.Array [Wire.kw "delete-page"; Wire.Array [Wire.Uuid uuid; Wire.Map []]]], Applied)
      in
      guard ();
      let* result = match ops with
        | [] -> Js.Promise.resolve Wire.Nil
        | _ -> Sdk_util.apply_ops_for_repo ~origin:Sdk ~before_commit:guard
            ~validate_ops:(fun ops -> try check_wire (Wire.Array ops) with Rejected error -> stop error)
            ~refresh:false repo ops (Wire.Map []) in
      guard ();
      let confirm_created uuids =
        if uuids <> [] then
          match Wire.get result "blocks" with
          | Some (Wire.Array blocks) when List.length blocks = List.length uuids ->
              List.iter2 (fun block uuid ->
                match Sdk_util.block_uuid_of block with
                | Some actual when String.lowercase_ascii actual = String.lowercase_ascii uuid -> ()
                | _ -> stop Runtime_failure) blocks uuids
          | _ -> stop Runtime_failure in
      match inserted with
      | Defined ident ->
          let* prop = Sdk_util.get_by_id_for_repo repo (Wire.kw ident) in
          guard ();
          if prop = Wire.Nil then stop Runtime_failure;
          Js.Promise.resolve (Query_result (checked_json Sdk_convert.result_json_of_wire prop))
      | Applied -> Js.Promise.resolve Mutation_applied
      | Created_block uuid -> confirm_created [uuid]; Js.Promise.resolve (Block_created uuid)
      | Created_blocks uuids -> confirm_created uuids; Js.Promise.resolve (Blocks_created uuids)
      | Renamed -> Js.Promise.resolve Page_renamed
      | Page_identity uuid -> page_reply uuid
      | Inserted inserted_uuid ->
          let* wire = Sdk_util.get_entity_for_repo repo inserted_uuid in
          guard ();
          (match entity_result Sdk_convert.result_json_of_wire wire with
           | Ok (Some value) -> Js.Promise.resolve (Block (Some value))
           | Ok None -> stop Runtime_failure
           | Error error -> stop error)
      | Created ->
          let uuid = match Wire.elems result with [ _; Wire.Uuid uuid ] | [ _; Wire.String uuid ] -> uuid
            | _ -> stop Runtime_failure in
          page_reply uuid
    in
    Ui_task.create ~cancel:(fun () -> cancelled := true) (fun ~resolve ~reject:_ ->
      try ignore (Js.Promise.catch (fun _ -> resolve (Error !failure); Js.Promise.resolve ())
        (Js.Promise.then_ (fun reply -> resolve (Ok reply); Js.Promise.resolve ()) (run ())))
      with Rejected error -> resolve (Error error))
  in
  let block_tree identity =
    match identity, snapshot.Model.repo with
    | Page_name _, _ -> immediate (fun () -> Error Invalid_request)
    | _, None -> immediate (fun () -> Ok None)
    | _, Some repo ->
        Ui_task.bind (lookup Sdk_convert.json_of_wire identity) (function
          | Error error -> Ui_task.resolve (Error error)
          | Ok None -> Ui_task.resolve (Ok None)
          | Ok (Some root) ->
              let json = reply_value (Block (Some root)) in
              let uuid = match Json.get "uuid" json with
                | Some (Json.String uuid) -> uuid
                | _ -> invalid_arg "Block is missing its UUID" in
              let node_id node = match Json.get "id" node with
                | Some (Json.Number id) when id >= 1. && id <= 2147483647. && Float.floor id = id -> int_of_float id
                | _ -> raise (Rejected Runtime_failure) in
              let node_children node = match Json.get "children" node with
                | Some (Json.Array nodes) -> nodes
                | _ -> raise (Rejected Runtime_failure) in
              let tree_read = await (fun () -> Runtime.invoke3 "thread-api/get-page-blocks-tree"
                (Wire.String repo) (Wire.Array [Wire.kw "block/uuid"; Wire.Uuid uuid]) (Wire.Map []))
                (fun wire ->
                  let tree = checked_json Sdk_convert.json_of_wire wire in
                  let children = match tree with
                    | Json.Array [|node|] when Json.get "uuid" node = Some (Json.String uuid) ->
                        Json.Array (node_children node)
                    | Json.Array _ -> tree
                    | _ -> raise (Rejected Runtime_failure) in
                  let ids = ref [] in
                  let rec collect = function
                    | Json.Array nodes -> Array.iter (fun node ->
                        ids := node_id node :: !ids;
                        collect (Json.Array (node_children node))) nodes
                    | _ -> raise (Rejected Runtime_failure) in
                  collect children;
                  Ok (children, List.sort_uniq Stdlib.compare !ids)) in
              Ui_task.bind tree_read (function
                | Error error -> Ui_task.resolve (Error error)
                | Ok (children, ids) ->
                    let rebuild nested = match json with
                      | Json.Object fields -> Result.map Option.some
                          (entity (Json.Object (("children", nested) :: List.remove_assoc "children" fields)))
                      | _ -> Error Runtime_failure in
                    if ids = [] then immediate (fun () -> rebuild children)
                    else await (fun () -> get_many repo ids) (fun wire ->
                      let properties = Hashtbl.create (List.length ids) in
                      List.iter2 (fun id metadata ->
                        if Wire.map_get_int metadata "db/id" <> Some id then raise (Rejected Runtime_failure);
                        let property_values = match Wire.get metadata "block/properties" with
                          | Some (Wire.Map _ as property_wire) -> checked_json Sdk_convert.json_of_wire property_wire
                          | _ -> raise (Rejected Runtime_failure) in
                        Hashtbl.add properties id property_values) ids (Wire.elems wire);
                      let rec hydrate = function
                        | Json.Array nodes -> Json.Array (Array.map (fun node ->
                            match node with
                            | Json.Object fields -> Json.Object (
                                ("properties", Hashtbl.find properties (node_id node)) ::
                                ("children", hydrate (Json.Array (node_children node))) ::
                                List.remove_assoc "properties" (List.remove_assoc "children" fields))
                            | _ -> raise (Rejected Runtime_failure)) nodes)
                        | _ -> raise (Rejected Runtime_failure) in
                      rebuild (hydrate children))))
  in
  let page_linked_references identity =
    match snapshot.Model.repo with
    | None -> immediate (fun () -> Ok None)
    | Some repo ->
        Ui_task.bind (lookup_with (fun wire -> match Wire.map_get_int wire "db/id" with
          | Some id -> Ok id | None -> Error Runtime_failure) identity) (function
          | Error error -> Ui_task.resolve (Error error)
          | Ok None -> Ui_task.resolve (Ok None)
          | Ok (Some target_id) ->
              let references = await (fun () -> Runtime.invoke2 "thread-api/get-block-refs"
                (Wire.String repo) (Wire.Int target_id)) (fun wire ->
                  check_wire wire;
                  match wire with
                  | Wire.Array blocks | Wire.List blocks -> Ok blocks
                  | _ -> Error Runtime_failure) in
              Ui_task.bind references (function
                | Error error -> Ui_task.resolve (Error error)
                | Ok blocks ->
                    let groups = Hashtbl.create 16 in
                    let page_order_rev = ref [] in
                    let page_id block = match Wire.get block "block/page" with
                      | Some (Wire.Int id) -> Some id
                      | Some (Wire.Map _ as page) -> Wire.map_get_int page "db/id"
                      | _ when Option.is_some (Wire.get block "block/name") -> Wire.map_get_int block "db/id"
                      | _ -> None in
                    let grouped = List.for_all (fun block -> match page_id block with
                      | None -> false
                      | Some id ->
                          if not (Hashtbl.mem groups id) then page_order_rev := id :: !page_order_rev;
                          let existing = Option.value ~default:[] (Hashtbl.find_opt groups id) in
                          Hashtbl.replace groups id (block :: existing);
                          true) blocks in
                    if not grouped then Ui_task.resolve (Error Runtime_failure)
                    else if blocks = [] then Ui_task.resolve (Ok (Some []))
                    else
                      let page_ids = List.rev !page_order_rev in
                      await (fun () -> get_many repo page_ids) (fun wire ->
                          let pages = Wire.elems wire in
                          let result = List.map2 (fun id page_wire ->
                            if Wire.map_get_int page_wire "db/id" <> Some id then raise (Rejected Runtime_failure);
                            let page_entity = match entity (checked_json Sdk_convert.result_json_of_wire page_wire) with
                              | Ok converted_page -> converted_page | Error error -> raise (Rejected error) in
                            let reference_entities = List.rev (Hashtbl.find groups id) |> List.map (fun reference_wire ->
                              match entity (checked_json Sdk_convert.json_of_wire reference_wire) with
                              | Ok reference_entity -> reference_entity | Error error -> raise (Rejected error)) in
                            page_entity, reference_entities) page_ids pages in
                          let reply = Page_linked_references (Some result) in
                          match validate_value (reply_value reply) with
                          | Ok () -> Ok (Some result)
                          | Error error -> Error error)))
  in
  let current_block () =
    match editing, selected with
    | Some (editor, _, _), _ -> lookup Sdk_convert.json_of_wire (Uuid editor.uuid)
    | None, uuid :: _ -> lookup Sdk_convert.json_of_wire (Uuid uuid)
    | None, [] -> immediate (fun () -> Ok None)
  in
  let current_page () =
    match snapshot.Model.repo, context_page () with
    | Some repo, Some page ->
        (match page.Model.page_uuid with
         | Some uuid ->
             await (fun () -> Sdk_util.get_by_id_for_repo repo (Wire.Uuid uuid))
               (fun wire -> page_result (checked_json Sdk_convert.result_json_of_wire wire))
         | None -> immediate (fun () ->
             let json = Json.Object ["title", Json.String page.page_title;
                                     "name", Json.String page.page_title] in
             page_result json))
    | _ -> immediate (fun () -> page_result Json.Null)
  in
  let entities convert wire =
    match checked_json convert wire with
    | Json.Null -> Ok []
    | Json.Array values ->
        Array.fold_left (fun result value ->
          Result.bind result (fun values ->
            Result.map (fun value -> value :: values) (entity value)))
          (Ok []) values |> Result.map List.rev
    | _ -> Error Runtime_failure
  in
  let current_page_blocks_tree () =
    match snapshot.Model.repo, context_page () with
    | Some repo, Some { Model.page_uuid = Some uuid; _ } ->
        await (fun () -> Runtime.invoke3 "thread-api/get-page-blocks-tree"
          (Wire.String repo)
          (Wire.Uuid uuid) (Wire.Map []))
          (entities Sdk_convert.json_of_wire)
    | _ -> immediate (fun () -> Ok [])
  in
  let selected_blocks () =
    match snapshot.Model.repo, selected with
    | Some repo, _ :: _ ->
        await (fun () -> Sdk_util.get_many_for_repo repo (List.map (fun uuid ->
            Wire.Uuid uuid) selected))
          (fun values ->
            let wire = Wire.Array (List.map (function
              | None | Some Wire.Nil -> raise (Rejected Stale_context)
              | Some value -> value) values) in
            entities Sdk_convert.json_of_wire wire)
    | _ -> immediate (fun () -> Ok [])
  in
  let property_key = function
    | Wire.Keyword key | Wire.String key ->
        if String.starts_with ~prefix:":" key
        then String.sub key 1 (String.length key - 1) else key
    | _ -> raise (Rejected Runtime_failure)
  in
  let property_fields = function
    | Wire.Nil -> []
    | Wire.Map fields -> fields
    | _ -> raise (Rejected Runtime_failure)
  in
  let properties ~page identity project =
    match identity, snapshot.Model.repo with
    | Page_name _, _ when not page -> immediate (fun () -> Error Invalid_request)
    | _, None -> immediate (fun () -> Ok Json.Null)
    | _, Some repo ->
        let key = match identity with
          | Entity_id id -> Js.Json.number (float_of_int id)
          | Uuid uuid | Page_name uuid -> Js.Json.string uuid in
        let source = await (fun () -> Sdk_util.get_entity_json_for_repo repo key)
          (function
            | Wire.Nil -> Ok None
            | block ->
                if page && Option.is_none (Wire.map_get_string block "block/name")
                then Error Invalid_request
                else match Wire.map_get_int block "db/id" with
                  | None -> Error Runtime_failure
                  | Some id ->
                      let own = property_fields (Option.value ~default:Wire.Nil
                        (Wire.get block "block/properties")) in
                      Ok (Some (id, own))) in
        Ui_task.bind source (function
          | Error error -> Ui_task.resolve (Error error)
          | Ok None -> immediate (fun () -> Ok Json.Null)
          | Ok (Some (id, own)) ->
              await (fun () -> Runtime.invoke2 "thread-api/get-block-class-default-properties"
                (Wire.String repo) (Wire.Int id))
                (fun defaults ->
                  let value = project own (property_fields defaults) in
                  Ok (checked_json Sdk_convert.json_of_wire value)))
  in
  let block_property identity key =
    let key = property_ident_value key in
    properties ~page:false identity (fun own defaults ->
      let find fields = List.find_map (fun (name, value) ->
        if property_key name = key then Some value else None) fields in
      match find own with
      | Some value -> value
      | None -> Option.value ~default:Wire.Nil (find defaults))
  in
  let page_properties identity =
    properties ~page:true identity (fun own defaults ->
      let keys = Hashtbl.create (List.length own) in
      List.iter (fun (key, _) -> Hashtbl.replace keys (property_key key) ()) own;
      let inherited = List.filter (fun (key, _) ->
        not (Hashtbl.mem keys (property_key key))) defaults in
      Wire.Map (List.map (fun (key, value) ->
        Wire.String (":" ^ property_key key), value) (inherited @ own)))
  in
  let today_page () = lookup Sdk_convert.result_json_of_wire (Page_name today) in
  let all_pages () =
    match snapshot.Model.repo with
    | None -> immediate (fun () -> Ok [])
    | Some repo ->
        await (fun () -> Runtime.invoke2 "thread-api/q" (Wire.String repo)
          (Wire.Array [Wire.String
            "[:find [(pull ?page [:db/id :block/uuid :block/name :block/title :block/created-at :block/updated-at]) ...] :where [?page :block/name] [(get-else $ ?page :logseq.property/hide? false) ?hide] [(false? ?hide)]]"]))
          (fun wire ->
            check_wire wire;
            let rows = match wire with
              | Wire.Array rows | Wire.List rows | Wire.Set rows -> rows
              | _ -> raise (Rejected Runtime_failure) in
            let title block = match Wire.map_get_string block "block/title" with
              | Some title -> title | None -> raise (Rejected Runtime_failure) in
            let compare_page first second =
              match String.compare (title first) (title second) with
              | 0 -> Stdlib.compare (Wire.map_get_int first "db/id") (Wire.map_get_int second "db/id")
              | order -> order in
            entities Sdk_convert.result_json_of_wire
              (Wire.Array (List.sort compare_page rows)))
  in
  let query request =
    match snapshot.Model.repo with
    | None -> immediate (fun () -> Error Invalid_request)
    | Some repo ->
        let inputs = query_inputs request |> Array.to_list
          |> List.map (fun value -> Sdk_convert.wire_of_json value) in
        let options = Wire.Map (
          (Wire.kw "today-title", Wire.String (Dates.today ())) ::
          (match Option.bind (context_page ()) (fun page -> page.Model.page_uuid) with
           | None -> []
           | Some uuid -> [Wire.kw "current-page", Wire.String uuid])) in
        let resolved = await (fun () ->
          Runtime.invoke3 "thread-api/resolve-query-inputs"
            (Wire.String repo) (Wire.Array inputs) options)
          (fun value ->
            check_wire value;
            match value with
            | Wire.Array inputs | Wire.List inputs -> Ok inputs
            | _ -> Error Runtime_failure) in
        Ui_task.bind resolved (function
          | Error error -> Ui_task.resolve (Error error)
          | Ok inputs ->
              await (fun () -> Runtime.invoke2 "thread-api/q" (Wire.String repo)
                (Wire.Array (Wire.String (query_text request) :: inputs)))
                (fun value -> Ok (checked_json (Sdk_convert.json_of_wire ~camel:false) value)))
  in
  let simple_query request =
    match snapshot.Model.repo with
    | None -> immediate (fun () -> Error Invalid_request)
    | Some repo ->
        (* The legacy simple-query language is a graph database service, not
           something a sandboxed plugin can reproduce from entity reads without
           copying the whole graph. Reuse the existing worker DSL endpoint and
           project the same legacy block attributes; the host adds only this
           capability boundary, not a kanban-specific evaluator. *)
        (* query-dsl returns rows as tuple arrays; simple queries have one
           pulled block in each tuple. Unwrap only that envelope rather
           than recursively flattening arbitrary arrays. *)
        let rec flatten rows acc =
          match rows with
          | [] -> List.rev acc
          | row :: rest ->
              let values = match row with
                | Wire.Array values | Wire.List values -> values
                | value -> [value]
              in
              flatten rest (List.fold_left (fun acc value -> value :: acc) acc values)
        in
        (* cljs db-block-attrs: `*` is required for user and built-in
           properties such as logseq.property/status and priority. Keep
           each result to the matched entity itself; pulling reverse
           parents would embed unbounded descendant outlines in the row. *)
        let opts =
          Wire.Map
            [ ( Wire.kw "block-attrs"
              , Wire.String
                  "[* {:block/page [:db/id :block/name :block/title :block/journal-day]} {:logseq.property/status [:db/id :db/ident :block/name :block/title]} {:logseq.property/priority [:db/id :db/ident :block/name :block/title]}]" )
            ]
        in
        await
          (fun () -> Runtime.invoke3 "thread-api/query-dsl-query" (Wire.String repo) (Wire.String (query_text request)) opts)
          (fun value ->
            check_wire value;
            let rows = match value with Wire.Array rows | Wire.List rows -> rows | _ -> [] in
            Ok (Sdk_convert.json_of_wire (Wire.List (flatten rows []))))
  in
  let services : Plugin_broker.services = {
    current;
    get_editing_context = (fun () -> immediate (fun () ->
      match context () with
      | Ok (Some value) -> Ok value
      | Ok None -> Error Invalid_request
      | Error error -> Error error));
  } in
  let reads : Plugin_broker.read_services = {
    editing_state = (fun () -> immediate context);
    current_block;
    current_page;
    get_block = lookup Sdk_convert.json_of_wire;
    get_block_tree = block_tree;
    get_page = lookup Sdk_convert.result_json_of_wire;
    page_linked_references;
    sibling_block;
    current_page_blocks_tree;
    selected_blocks;
    block_property;
    page_properties;
    today_page;
    all_pages;
    block_properties;
    page_blocks_tree;
    block_children;
    query;
    schema_read = (fun request -> match snapshot.Model.repo with
      | None -> immediate (fun () -> Error Invalid_request)
      | Some repo -> await (fun () -> read_schema repo id request)
          (fun value -> Ok (checked_json Sdk_convert.result_json_of_wire value)));
    simple_query;
    log = (fun level text -> immediate (fun () ->
      let message = "[plugin:" ^ plugin_id_value id ^ "] " ^ text in
      (match level with
       | Log_error | Log_warn -> Ui_services.log_error_message message
       | Log_debug | Log_info -> Ui_services.log_info message);
      Ok ()));
  } in
  services, reads, ({apply} : Plugin_broker.write_services)

let capture_editor ~id = capture_editor_impl ~id ()

let capture_editor_with_editing_transform ~editing_transform ~id =
  capture_editor_impl ~editing_transform ~id ()

let capture_editor_with_selection ~id selected_override =
  capture_editor_impl ~selected_override ~id ()

let capture ~id =
  let services, reads, _ = capture_editor ~id in
  services, reads


(* Generic clipboard and notification actions are platform shell services.
   They are exposed through the broker hook once this host service module is
   linked; neither service carries any kanban/plugin-domain knowledge. *)
let () =
  Plugin_broker.ui_action_services_hook := (fun () ->
    Some {
      Plugin_broker.clipboard_write_text = (fun text ->
        Ui_task.bind (Ui_services.clipboard_write_text text) (fun () -> Ui_task.resolve (Ok ())));
      show_toast = (fun message severity ->
        let key = Ui_services.env_random_uuid () in
        Ui_services.dom_dispatch_json "ls:toast"
          (Json.Object ["msg", Json.String message; "cls", Json.String severity; "key", Json.String key]);
        Ui_task.resolve (Ok key));
    })
