(* Graph configuration is persisted only under the repo's logseq/config.edn. *)

open Promise_ext
open Sdk_util

let config_path = "logseq/config.edn"
let global_config_path = "config/config.edn"

let published_config : Wire.t option ref = ref None
let global_config = ref (Wire.Map [])
let db_default_config = Edn.parse
  {|{:feature/enable-search-remove-accents? true
     :ui/auto-expand-block-refs? true
     :default-queries
     {:journals
      [{:title-key :journal.default-query/doing
        :title-icon "InProgress50"
        :query [:find (pull ?b [*])
                :in $ ?start ?today
                :where
                [?p :block/journal-day ?d]
                [(>= ?d ?start)]
                [(<= ?d ?today)]
                [?b :block/page ?p]
                (task ?b #{"Doing"})]
        :inputs [:14d :today]
        :collapsed? true}
       {:title-key :journal.default-query/todo
        :title-icon "Todo"
        :query [:find (pull ?b [*])
                :in $ ?start ?next
                :where
                [?p :block/journal-day ?d]
                [(> ?d ?start)]
                [(< ?d ?next)]
                [?b :block/page ?p]
                (task ?b #{"Todo"})]
        :inputs [:today :7d-after]
        :group-by-page? false
        :collapsed? true}]}
     :ui/hide-empty-properties? false
     :ui/mask-email? true}|}

let merge_configs current next =
  match current, next with
  | Wire.Map current, Wire.Map next ->
      let kept =
        List.filter (fun (key, _) -> not (List.mem_assoc key next)) current in
      let updated =
        List.map (fun (key, value) ->
          let value = match List.assoc_opt key current, value with
            | Some (Wire.Map previous), Wire.Map newer ->
                let kept =
                  List.filter (fun (key, _) -> not (List.mem_assoc key newer))
                    previous in
                Wire.Map (kept @ newer)
            | _ -> value in
          key, value) next in
      Wire.Map (kept @ updated)
  | Wire.Map _, _ -> current
  | _, Wire.Map _ -> next
  | _ -> Wire.Map []

let on_graph_shortcuts = ref (fun (_ : string) (_ : Wire.t option) -> ())

let effective_config repo graph =
  !on_graph_shortcuts repo (Wire.get graph "shortcuts");
  merge_configs (merge_configs db_default_config !global_config) graph

let start_of_week config =
  match config with
  | Wire.Map entries ->
      (match List.assoc_opt (Wire.Keyword "start-of-week") entries with
       | None -> 6
       | Some (Wire.Int day) when day>=0 && day<=6 -> day
       | Some _ -> invalid_arg "Graph start-of-week must be an integer between zero and six")
  | _ -> invalid_arg "Graph configuration must be an EDN map"

exception Config_duplicate_key of string
exception Config_schema_error of string list

let lookup_entry entries name = List.assoc_opt (Wire.Keyword name) entries

let is_int = function Wire.Int _ | Wire.Int64 _ -> true | _ -> false
let is_bool = function Wire.Bool _ -> true | _ -> false
let is_string = function Wire.String _ -> true | _ -> false
let is_keyword = function Wire.Keyword _ -> true | _ -> false
let is_map = function Wire.Map _ -> true | _ -> false
let is_some = function Wire.Nil -> false | _ -> true
let is_sequential = function Wire.Array _ | Wire.List _ -> true | _ -> false
let vector_all pred = function Wire.Array values -> List.for_all pred values | _ -> false

let enum_keyword names = function
  | Wire.Keyword name -> List.mem name names
  | _ -> false

let string_or_false_or_string_vector value =
  match value with
  | Wire.String _ | Wire.Bool false -> true
  | Wire.Array values -> List.for_all is_string values
  | _ -> false

let string_or_string_vector value =
  match value with
  | Wire.String _ -> true
  | Wire.Array values -> List.for_all is_string values
  | _ -> false

let string_keyword_or_symbol = function
  | Wire.String _ | Wire.Keyword _ | Wire.Symbol _ -> true
  | _ -> false

let sequential_or_symbol = function
  | Wire.Symbol _ -> true
  | value -> is_sequential value

let map_of key_pred value_pred = function
  | Wire.Map entries -> List.for_all (fun (key, value) -> key_pred key && value_pred value) entries
  | _ -> false

let optional_map entries_spec = function
  | Wire.Map entries ->
      List.for_all
        (fun (name, pred) ->
          match lookup_entry entries name with
          | None -> true
          | Some value -> pred value)
        entries_spec
  | _ -> false

let command_tuple = function
  | Wire.Array (Wire.String _ :: Wire.String _ :: rest) -> List.length rest <= 3
  | Wire.Array (Wire.String _ :: Wire.Array values :: rest) ->
      List.length rest <= 3 && List.for_all is_some values
  | _ -> false

let duplicate_key value =
  let rec walk value =
    match value with
    | Wire.Map entries ->
        let seen = Hashtbl.create (max 4 (List.length entries)) in
        let rec entries_duplicate = function
          | [] -> None
          | (key, value) :: rest ->
              let repr = Edn.to_string key in
              if Hashtbl.mem seen repr then Some repr
              else begin
                Hashtbl.add seen repr ();
                match walk value with
                | Some _ as duplicate -> duplicate
                | None -> entries_duplicate rest
              end
        in
        entries_duplicate entries
    | Wire.Array values | Wire.List values | Wire.Set values ->
        List.find_map walk values
    | Wire.Tagged (_, value) -> walk value
    | _ -> None
  in
  walk value

let schema_week_day = function
  | Wire.Int day -> day >= 0 && day <= 6
  | Wire.Int64 day -> day >= Int64.zero && day <= Int64.of_int 6
  | _ -> false

let config_schema_rules =
  [ ("meta/version", is_int, "an integer")
  ; ("ui/enable-tooltip?", is_bool, "a boolean")
  ; ("ui/show-brackets?", is_bool, "a boolean")
  ; ("feature/enable-search-remove-accents?", is_bool, "a boolean")
  ; ("feature/markdown-mirror?", is_bool, "a boolean")
  ; ("feature/enable-flashcards?", is_bool, "a boolean")
  ; ("feature/disable-scheduled-and-deadline-query?", is_bool, "a boolean")
  ; ("scheduled/future-days", is_int, "an integer")
  ; ("start-of-week", schema_week_day, "an integer between zero and six")
  ; ("custom-css-url", is_string, "a string")
  ; ("custom-js-url", is_string, "a string")
  ; ("export/bullet-indentation", enum_keyword [ "eight-spaces"; "four-spaces"; "two-spaces"; "tab" ],
     "one of :eight-spaces, :four-spaces, :two-spaces, or :tab")
  ; ("publishing/all-pages-public?", is_bool, "a boolean")
  ; ("default-home",
     optional_map
       [ ("page", is_string)
       ; ("sidebar", string_or_string_vector) ],
     "a valid default-home map")
  ; ("shortcuts", map_of is_keyword string_or_false_or_string_vector,
     "a keyword map of shortcut strings, false, or string vectors")
  ; ("shortcut/doc-mode-enter-for-new-block?", is_bool, "a boolean")
  ; ("block/title-max-length", is_int, "an integer")
  ; ("ui/show-command-doc?", is_bool, "a boolean")
  ; ("ui/show-empty-bullets?", is_bool, "a boolean")
  ; ("ui/show-full-blocks?", is_bool, "a boolean")
  ; ("ui/show-task-history?", is_bool, "a boolean")
  ; ("ui/hide-empty-properties?", is_bool, "a boolean")
  ; ("ui/auto-expand-block-refs?", is_bool, "a boolean")
  ; ("query/views", map_of is_keyword sequential_or_symbol,
     "a keyword map of query forms or function symbols")
  ; ("query/result-transforms", map_of is_keyword sequential_or_symbol,
     "a keyword map of transform forms or function symbols")
  ; ("default-queries",
     optional_map [ ("journals", vector_all is_map) ],
     "a valid default-queries map")
  ; ("commands", vector_all command_tuple,
     "a vector of [label command] tuples")
  ; ("outliner/block-title-collapse-enabled?", is_bool, "a boolean")
  ; ("macros", map_of string_keyword_or_symbol is_string,
     "a string/keyword/symbol map of macro strings")
  ; ("ref/default-open-blocks-level", is_int, "an integer")
  ; ("mobile/photo",
     optional_map
       [ ("allow-editing?", is_bool)
       ; ("quality", is_int) ],
     "a valid mobile photo map")
  ; ("mobile",
     optional_map
       [ ("gestures/disabled-in-block-with-tags", vector_all is_string) ],
     "a valid mobile map")
  ; ("editor/extra-codemirror-options", is_map, "a map")
  ; ("editor/logical-outdenting?", is_bool, "a boolean")
  ; ("editor/preferred-pasting-file?", is_bool, "a boolean")
  ; ("quick-capture-templates",
     optional_map [ ("text", is_string); ("media", is_string) ],
     "a valid quick-capture-templates map")
  ; ("quick-capture-options",
     optional_map
       [ ("insert-today?", is_bool)
       ; ("redirect-page?", is_bool)
       ; ("default-page", is_string)
       ; ("prettify-url?", is_bool) ],
     "a valid quick-capture-options map") ]

let non_empty_array values =
  match values with
  | [] -> None
  | _ -> Some (Wire.Array values)

let filter_map_entries key_pred value_pred entries =
  match List.filter (fun (key, value) -> key_pred key && value_pred value) entries with
  | [] -> None
  | entries -> Some (Wire.Map entries)

let sanitize_string_or_string_vector = function
  | Wire.String _ as value -> Some value
  | Wire.Array values -> non_empty_array (List.filter is_string values)
  | _ -> None

let sanitize_optional_entry entries_spec (key, value) =
  match key with
  | Wire.Keyword name -> (
      match List.assoc_opt name entries_spec with
      | None -> Some (key, value)
      | Some pred when pred value -> Some (key, value)
      | Some _ ->
          (match name, value with
           | "sidebar", _ ->
               Option.map (fun value -> key, value)
                 (sanitize_string_or_string_vector value)
           | "journals", Wire.Array rows ->
               Option.map (fun value -> key, value)
                 (non_empty_array (List.filter is_map rows))
           | "gestures/disabled-in-block-with-tags", Wire.Array values ->
               Option.map (fun value -> key, value)
                 (non_empty_array (List.filter is_string values))
           | _ -> None))
  | _ -> Some (key, value)

let sanitize_optional_map entries_spec entries =
  Some
    (Wire.Map
       (List.filter_map (sanitize_optional_entry entries_spec) entries))

let sanitize_schema_value name value =
  match name, value with
  | "commands", Wire.Array rows ->
      non_empty_array (List.filter command_tuple rows)
  | "shortcuts", Wire.Map entries ->
      filter_map_entries is_keyword string_or_false_or_string_vector entries
  | "query/views", Wire.Map entries ->
      filter_map_entries is_keyword sequential_or_symbol entries
  | "query/result-transforms", Wire.Map entries ->
      filter_map_entries is_keyword sequential_or_symbol entries
  | "macros", Wire.Map entries ->
      filter_map_entries string_keyword_or_symbol is_string entries
  | "default-home", Wire.Map entries ->
      sanitize_optional_map
        [ ("page", is_string); ("sidebar", string_or_string_vector) ]
        entries
  | "default-queries", Wire.Map entries ->
      sanitize_optional_map [ ("journals", vector_all is_map) ] entries
  | "mobile/photo", Wire.Map entries ->
      sanitize_optional_map
        [ ("allow-editing?", is_bool); ("quality", is_int) ]
        entries
  | "mobile", Wire.Map entries ->
      sanitize_optional_map
        [ ("gestures/disabled-in-block-with-tags", vector_all is_string) ]
        entries
  | "quick-capture-templates", Wire.Map entries ->
      sanitize_optional_map
        [ ("text", is_string); ("media", is_string) ]
        entries
  | "quick-capture-options", Wire.Map entries ->
      sanitize_optional_map
        [ ("insert-today?", is_bool)
        ; ("redirect-page?", is_bool)
        ; ("default-page", is_string)
        ; ("prettify-url?", is_bool) ]
        entries
  | _ -> None

let schema_rule name =
  List.find_opt (fun (rule_name, _, _) -> rule_name = name) config_schema_rules

let sanitize_config_entries entries =
  List.filter_map
    (fun ((key, value) as entry) ->
      match key with
      | Wire.Keyword name -> (
          match schema_rule name with
          | Some (_, pred, _) when not (pred value) ->
              Option.map (fun sanitized -> key, sanitized)
                (sanitize_schema_value name value)
          | _ -> Some entry)
      | _ -> Some entry)
    entries

let config_schema_errors entries =
  List.concat_map
    (fun (name, pred, expected) ->
      match lookup_entry entries name with
      | None -> []
      | Some value when pred value -> []
      | Some _ -> [ ":" ^ name ^ " should be " ^ expected ])
    config_schema_rules

let validate_config_schema config =
  match config with
  | Wire.Map entries ->
      (match duplicate_key config with
       | Some key -> raise (Config_duplicate_key key)
       | None ->
           match config_schema_errors entries with
           | [] -> config
           | errors -> raise (Config_schema_error errors))
  | _ -> invalid_arg "Graph configuration must be an EDN map"

(* Runtime loading validates only the values that must be executable. Invalid
   files are replaced with an empty config at the read boundary, while invalid
   entries in otherwise valid files are ignored after reporting them. *)
let validate_config config = ignore (start_of_week config); config

(* Graph preferences number Monday as zero; host calendar weekdays start at Sunday. *)
let calendar_week_starts_on () =
  (start_of_week (Runtime.model ()).Model.graph_config + 1) mod 7

let report_config_error ?(path = config_path) = function
  | Edn.Parse_error _ -> Toast.error (I18n.t1 "file.config/read-failed-title" path)
  | Sys_error _ -> Toast.error (I18n.t1 "file.config/read-failed-title" path)
  | Config_duplicate_key key ->
      Toast.error (I18n.tf "file/config-duplicate-keys" [ path; key ])
  | Config_schema_error errors ->
      Toast.error
        (I18n.t1 "file.config/error-title" path ^ "\n" ^ String.concat "\n" errors)
  | Invalid_argument _ -> Toast.error (I18n.t1 "file.config/invalid-title" path)
  | error -> raise error

let sanitize_config_schema ?(path = config_path) config =
  match config with
  | Wire.Map entries -> (
      match duplicate_key config with
      | Some key -> raise (Config_duplicate_key key)
      | None ->
          match config_schema_errors entries with
          | [] -> config
          | errors ->
              report_config_error ~path (Config_schema_error errors);
              Wire.Map (sanitize_config_entries entries))
  | _ -> config

let validate_runtime_config ?(path = config_path) config =
  validate_config (sanitize_config_schema ~path config)

let parse_config ?(path = config_path) content =
  validate_runtime_config ~path (Edn.parse content)

let parse_config_or_default ?(path = config_path) content =
  try parse_config ~path content
  with
  | (Edn.Parse_error _ | Invalid_argument _ | Config_duplicate_key _
    | Config_schema_error _) as error ->
      report_config_error ~path error;
      Wire.Map []

let validate_config_content content =
  validate_config_schema (validate_config (Edn.parse content))

let note_file_saved repo path content =
  if path=config_path then
    match parse_config content with
    | config ->
        Runtime.send
          (Action.Graph_config_loaded (repo, effective_config repo config));
        (* :custom-css-url may have changed — re-apply like cljs
           restore-repo-config! → add-style-if-exists! *)
        ignore (Custom_css.reset_for_repo repo)
    | exception (Edn.Parse_error _ | Invalid_argument _ | Config_duplicate_key _ | Config_schema_error _ as error) -> report_config_error error
  else Custom_css.on_file_saved path content

let validate_config_file_structure config =
  match duplicate_key config with
  | Some key -> raise (Config_duplicate_key key)
  | None -> (
      match config with
      | Wire.Map entries -> entries
      | _ -> invalid_arg "Graph configuration must be an EDN map")

let read_repo_config_text repo =
  let* content = Runtime.invoke2 "thread-api/get-file-content" (Wire.String repo)
    (Wire.String config_path) in
  let config = match content with
    | Wire.Nil -> "{}"
    | Wire.String text when String.trim text="" -> "{}"
    | Wire.String text -> text
    | _ -> invalid_arg "Graph configuration file must be text" in
  Js.Promise.resolve config

let read_repo_config repo =
  let* text = read_repo_config_text repo in
  Js.Promise.resolve (parse_config_or_default text)

(* Keep the source around each top-level value: reprinting the parsed map
   would discard comments, blank lines and the layout of nested queries. *)
let edit_config text transform =
  let rec next i =
    let i = Edn.skip_ws text i in
    if i + 1 < String.length text && text.[i] = '#' && text.[i+1] = '_' then
      next (snd (Edn.parse_value text (i+2)))
    else i
  in
  let rec entries acc i =
    let start = next i in
    if start >= String.length text then raise (Edn.Parse_error "Unterminated config map");
    if text.[start] = '}' then List.rev acc, start
    else
      let key, stop = Edn.parse_value text start in
      let value_start = next stop in
      let value, stop = Edn.parse_value text value_start in
      entries ((key, value, start, value_start, stop) :: acc) stop
  in
  let first = next 0 in
  if first >= String.length text || text.[first] <> '{' then
    invalid_arg "Graph configuration must be an EDN map";
  let spans, close = entries [] (first + 1) in
  let original = Wire.Map (List.map (fun (k,v,_,_,_) -> k,v) spans) in
  ignore (validate_config_file_structure original);
  let cfg = transform original in
  let pairs = validate_config_file_structure cfg in
  let pending = Hashtbl.of_seq (List.to_seq pairs) in
  let out = Buffer.create (String.length text) in
  let copy a b = Buffer.add_substring out text a (b - a) in
  let newline = if String.contains text '\r' then "\r\n" else "\n" in
  (* A quoted source value can touch its key; a replacement atom cannot. *)
  let append_form sep form =
    (match Buffer.nth out (Buffer.length out - 1) with
     | ' ' | '\t' | '\r' | '\n' | ',' | '{' -> ()
     | _ -> Buffer.add_string out sep);
    Buffer.add_string out form
  in
  let separator a b =
    let gap = String.sub text a (b - a) in
    if a = 0 || String.contains gap '\n' then gap
    else (if String.trim gap = "" then "" else gap) ^ newline ^ " "
  in
  let last = List.fold_left (fun last (key, old, start, value_start, stop) ->
    Buffer.add_string out (separator last start);
    (match Hashtbl.find_opt pending key with
     | None -> ()
     | Some value ->
         Hashtbl.remove pending key;
         if value = old then copy start stop
         else (copy start value_start; append_form " " (Edn.to_string value)));
    stop) 0 spans in
  let added = List.filter_map (fun (key, value) ->
    if Hashtbl.mem pending key then Some (Edn.to_string key ^ " " ^ Edn.to_string value)
    else None) pairs in
  if added = [] then copy last close
  else begin
    let gap = separator last close in
    Buffer.add_string out gap;
    if String.ends_with ~suffix:"\n" gap then Buffer.add_char out ' ';
    append_form (newline ^ " ") (String.concat (newline ^ " ") added);
    if String.contains (String.sub text last (close - last)) '\n' then
      Buffer.add_string out newline
  end;
  copy close (String.length text);
  cfg, Buffer.contents out

let set_global_config config =
  global_config := validate_runtime_config ~path:global_config_path config

let read_config repo =
  match !published_config with
  | Some config ->
      Js.Promise.resolve
        (validate_runtime_config (merge_configs db_default_config config))
  | None ->
      let contents =
        try Platform.global_config_contents ()
        with Sys_error _ as error ->
          report_config_error ~path:global_config_path error;
          Js.Promise.resolve None
      in
      let* content = contents in
      let global =
        match content with
        | None | Some "" -> Wire.Map []
        | Some text -> parse_config_or_default ~path:global_config_path text
      in
      let* graph = read_repo_config repo in
      let effective = merge_configs (merge_configs db_default_config global) graph in
      match validate_config effective with
      | config ->
          global_config := global;
          !on_graph_shortcuts repo (Wire.get graph "shortcuts");
          Js.Promise.resolve config
      | exception (Invalid_argument _ | Config_duplicate_key _ | Config_schema_error _ as error) ->
          (* Individual config files are sanitized above; this final fallback keeps
             merged defaults usable even if a future validation rule rejects them. *)
          report_config_error error;
          global_config := Wire.Map [];
          Js.Promise.resolve db_default_config

let config_mutations : (string, bool Js.Promise.t) Hashtbl.t = Hashtbl.create 4

let serialize_config_mutation repo operation =
  if Option.is_some !published_config then
    Js.Promise.reject (Invalid_argument "Published graph configuration is read-only")
  else
    let previous = Hashtbl.find_opt config_mutations repo in
    let release = ref (fun () -> ()) in
    let tail = Js.Promise.make (fun ~resolve ~reject:_ ->
      release := (fun () -> resolve true [@u])) in
    (* Install the tail before starting: native promise callbacks can run inline. *)
    Hashtbl.replace config_mutations repo tail;
    let finished () =
      (match Hashtbl.find_opt config_mutations repo with
       | Some current when current == tail -> Hashtbl.remove config_mutations repo
       | _ -> ());
      !release ()
    in
    let result = match previous with
      | Some pending -> let* _ = pending in operation ()
      | None -> (try operation () with error -> Js.Promise.reject error)
    in
    ignore
      ((let* () = result in finished ();Js.Promise.resolve ())
       |> Js.Promise.catch (fun _ -> finished ();Js.Promise.resolve ()));
    result

let persist_config repo (cfg, content) =
  let runtime_cfg=validate_runtime_config cfg in
  let now_ms = Int64.of_float (Js.Date.now ()) in
  let* result =
    Runtime.invoke "thread-api/transact"
      [ Wire.String repo
      ; Wire.Array
          [ Wire.Map
              (* file-block schema requires :block/uuid *)
              [ (Wire.kw "block/uuid", Wire.Uuid (Ui_services.env_random_uuid ()))
              ; (Wire.kw "file/path", Wire.String config_path)
              ; (Wire.kw "file/content", Wire.String content)
              ; (Wire.kw "file/created-at", Wire.Date_ms now_ms)
              ; (Wire.kw "file/last-modified-at", Wire.Date_ms now_ms)
              ]
          ]
      ; Wire.Map []
      ; Wire.Nil
      ]
  in
  if Rtc_error.is_error result then failwith "Failed to write graph configuration";
  Runtime.send
    (Action.Graph_config_loaded (repo, effective_config repo runtime_cfg));
  Js.Promise.resolve ()

let write_config repo cfg =
  let cfg = validate_config cfg in
  serialize_config_mutation repo (fun () -> persist_config repo (edit_config "{}" (fun _ -> cfg)))

let mutation_config_text repo =
  let* content =
    Runtime.invoke2 "thread-api/get-file-content" (Wire.String repo)
      (Wire.String config_path)
  in
  let default_text = "{:meta/version 1}
" in
  match content with
  | Wire.Nil -> Js.Promise.resolve default_text
  | Wire.String text when String.trim text = "" ->
      Js.Promise.resolve default_text
  | Wire.String text -> (
      try
        ignore (validate_config_file_structure (Edn.parse text));
        Js.Promise.resolve text
      with
      | (Edn.Parse_error _ | Invalid_argument _ | Config_duplicate_key _) as error ->
          report_config_error error;
          Js.Promise.resolve default_text)
  | _ -> invalid_arg "Graph configuration file must be text"

let mutate_config repo transform =
  serialize_config_mutation repo (fun () ->
    let* text = mutation_config_text repo in
    persist_config repo (edit_config text transform))

(* :app.getCurrentGraphConfigs [...keys] -> value at key path.
   Variadic: each positional arg is one key, so collect all of them. *)
let get_configs a b c d =
  let keys =
    List.concat_map
      (fun arg ->
        match Sdk_convert.wire_of_json (Sdk_json.of_js arg) with
        | Wire.String s -> [ s ]
        | Wire.Array xs | Wire.List xs -> List.filter_map Wire.as_string xs
        | _ -> [])
      [ a; b; c; d ]
  in
  let* cfg = read_config (repo ()) in
  let v =
    List.fold_left
      (fun m k ->
        match Wire.get m k with
        | Some v -> v
        | None -> Wire.Nil)
      cfg keys
  in
  resolved (Sdk_json.to_js (Sdk_convert.json_of_wire v))

(* :app.setCurrentGraphConfigs {k v...} -> merge into config.edn *)
let set_configs a _b _c _d =
  let repo = repo () in
  match Sdk_convert.wire_of_json (Sdk_json.of_js a) with
  | Wire.Map entries ->
      let* () = mutate_config repo (fun cfg ->
      let base =
        match cfg with Wire.Map kvs -> kvs
        | _ -> invalid_arg "Graph configuration must be an EDN map"
      in
      let keys =
        List.map
          (fun (k, _) ->
            match k with
            | Wire.String s -> Wire.Keyword s
            | other -> other)
          entries
      in
      let kept =
        List.filter (fun (ek, _) -> not (List.mem ek keys)) base
      in
      let added =
        List.map
          (fun (k, v) ->
            ( (match k with
               | Wire.String s -> Wire.Keyword s
               | other -> other)
            , keywordize_keys v ))
          entries
      in
      Wire.Map (kept @ added)) in
      resolved_nil
  | _ -> resolved_nil

let set_markdown_mirror repo config =
  let enabled = Wire.get config "feature/markdown-mirror?" = Some (Wire.Bool true) in
  ignore (Runtime.invoke2 "thread-api/markdown-mirror-set-enabled"
      (Wire.String repo) (Wire.Bool enabled)
    |> Js.Promise.catch (fun error ->
      Ui_services.log_error ("Markdown Mirror configuration failed", error);
      if Runtime.repo () = repo then Toast.error (I18n.t "settings.features/markdown-mirror-error");
      Js.Promise.resolve Wire.Nil))

let sync_markdown_mirror action =
  match action with
  | Action.Boot_graph_ready (repo, config)
  | Action.Graph_config_loaded (repo, config) when repo = Runtime.repo ()
      && Worker_client.supports_markdown_mirror () -> set_markdown_mirror repo config
  | _ -> ()
