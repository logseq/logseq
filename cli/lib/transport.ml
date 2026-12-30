open Cli_effect.Infix

type invoke_config = {
  base_url : Cli_primitive.url;
  timeout_span : float;
  profile_session : Profile_types.session option;
}

type event_type = Cli_primitive.keyword
type event_payload = Melange_edn_melange.any
type event_subscription = { close : unit -> unit Cli_effect.t }

let thread_api_method name = Edn_util.keyword_t ("thread-api/" ^ name)

module T = Transit_melange.Transit.Json
module E = Melange_edn_melange

let starts_with ~prefix value =
  let prefix_len = String.length prefix in
  String.length value >= prefix_len && String.sub value 0 prefix_len = prefix

let strip_prefix prefix value =
  if starts_with ~prefix value then
    String.sub value (String.length prefix)
      (String.length value - String.length prefix)
  else value

let transit_keyword_name keyword = strip_prefix ":" keyword
let value_of_transit value = T.to_edn value
let transit_json_of_value value = T.to_string (T.of_edn value)
let value_of_transit_string text = T.of_string text |> value_of_transit
let edn_of_value value = value
let value_of_edn value = value

let normalize_base_url base_url =
  let base_url = String.trim base_url in
  if base_url = "" then invalid_arg "base-url is required"
  else if
    String.length base_url > 0 && base_url.[String.length base_url - 1] = '/'
  then String.sub base_url 0 (String.length base_url - 1)
  else base_url

let find_substring_from ~needle haystack start =
  let needle_len = String.length needle in
  let haystack_len = String.length haystack in
  let rec matches needle_index haystack_index =
    needle_index = needle_len
    || haystack.[haystack_index] = needle.[needle_index]
       && matches (needle_index + 1) (haystack_index + 1)
  in
  let rec loop idx =
    match String.index_from_opt haystack idx needle.[0] with
    | None -> None
    | Some idx ->
        if idx + needle_len > haystack_len then None
        else if matches 0 idx then Some idx
        else loop (idx + 1)
  in
  if needle_len = 0 then Some start else loop start

let http_error_message status body =
  let fallback =
    if String.trim body = "" then
      "http request failed (" ^ string_of_int status ^ ")"
    else
      "http request failed (" ^ string_of_int status ^ ")\nhttp response: "
      ^ body
  in
  (* invoke errors arrive as a bare transit error map *)
  try
    match Edn_util.get_string (value_of_transit_string body) "message" with
    | Some message -> message
    | None -> fallback
  with _ -> fallback

let response_status response = Fetch.Response.status response
let success_status status = status >= 200 && status <= 299

let request ?timeout_span method_ uri ~headers ~body =
  Cli_platform.HTTP.request ?timeout_span method_ uri ~headers ~body
  >>= fun (response, body) ->
  let status = response_status response in
  if success_status status then Cli_effect.pure (response, body)
  else Cli_effect.error (Failure (http_error_message status body))

let method_name method_ = Edn_util.keyword_to_string method_ |> String.trim

(* the wire speaks bare transit both ways: the method travels as a
   percent-encoded query parameter, the request body is exactly the
   argsTransit string, and a success body is exactly the result transit —
   no JSON envelope on either side *)
let invoke_body args = transit_json_of_value (Edn_util.vector_vec args)

let invoke config method_ args =
  let base_url = normalize_base_url config.base_url in
  let stage = "transport.invoke:" ^ method_name method_ in
  Profile_types.time config.profile_session stage (fun () ->
      Cli_effect.map
        (fun (_response, body) -> value_of_transit_string body)
        (request ~timeout_span:config.timeout_span Fetch.Post
           (base_url ^ "/v1/invoke?method="
            ^ Js.Global.encodeURIComponent (method_name method_))
           ~headers:
             (Vec.of_array
                [|
                  ("Content-Type", "application/transit+json");
                  ("Accept", "application/transit+json");
                |])
           ~body:(invoke_body args)))

let repo_value repo = Edn_util.string (Cli_primitive.string_of_repo repo)

let caller_only options =
  Edn_util.assoc "notify-clients?" (Edn_util.bool false) (Edn_util.any options)

let thread_api_apply_outliner_ops config ~(repo : Cli_primitive.repo)
    ~(ops : Melange_edn_melange.vector Melange_edn_melange.t)
    ~(options : Melange_edn_melange.map Melange_edn_melange.t) =
  invoke config
    (thread_api_method "apply-outliner-ops")
    (Vec.of_array [| repo_value repo; Edn_util.any ops; caller_only options |])

let thread_api_backup_db_sqlite config ~(repo : Cli_primitive.repo) ~path =
  invoke config
    (thread_api_method "backup-db-sqlite")
    (Vec.of_array [| repo_value repo; Edn_util.string path |])

let thread_api_get_page_blocks_tree config ~repo ~root ~selector ~max_depth =
  let options = Vec.singleton (Edn_util.keyword "children-selector", selector) in
  let options =
    match max_depth with
    | None -> options
    | Some depth -> Vec.push_back options
        (Edn_util.keyword "max-depth", Edn_util.int64 (Int64.of_int depth))
  in
  invoke config (thread_api_method "get-page-blocks-tree")
    (Vec.of_array [| repo_value repo; Edn_util.int64 root; Edn_util.map_vec options |])

let thread_api_lookup_named config ~repo ~kind name selector =
  invoke config (thread_api_method "lookup-named")
    (Vec.of_array [| repo_value repo; Edn_util.string kind; Edn_util.string name; selector |])

let thread_api_get_favorite_pages config ~repo =
  invoke config (thread_api_method "get-favorite-pages") (Vec.singleton (repo_value repo))

let thread_api_set_page_favorite config ~repo ~uuid favorite =
  invoke config (thread_api_method "set-page-favorite")
    (Vec.of_array [|repo_value repo; Edn_util.uuid uuid; Edn_util.bool favorite|])

let thread_api_reorder_choice config ~repo ~ident ~source ~target =
  invoke config (thread_api_method "reorder-property-closed-value")
    (Vec.of_array [|repo_value repo; Edn_util.keyword ident; Edn_util.uuid source;
                    Edn_util.uuid target; Edn_util.bool false|])

let thread_api_get_property_closed_values config ~repo id =
  invoke config (thread_api_method "get-property-closed-values")
    (Vec.of_array [| repo_value repo; Edn_util.int64 id |])

let thread_api_parse_markdown_blocks config ~repo text =
  invoke config (thread_api_method "parse-markdown-blocks")
    (Vec.of_array [| repo_value repo; Edn_util.string text |])

let thread_api_cli_search config ~repo ~scope ~query ~include_hidden =
  invoke config (thread_api_method "cli-search")
    (Vec.of_array [| repo_value repo; Edn_util.string scope; Edn_util.string query;
                     Edn_util.bool include_hidden |])

let thread_api_cli_list_nodes config ~(repo : Cli_primitive.repo)
    ~(options : Melange_edn_melange.map Melange_edn_melange.t) =
  invoke config
    (thread_api_method "cli-list-nodes")
    (Vec.of_array [| repo_value repo; Edn_util.any options |])

let thread_api_cli_list_pages config ~(repo : Cli_primitive.repo)
    ~(options : Melange_edn_melange.map Melange_edn_melange.t) =
  invoke config
    (thread_api_method "cli-list-pages")
    (Vec.of_array [| repo_value repo; Edn_util.any options |])

let thread_api_cli_list_properties config ~(repo : Cli_primitive.repo)
    ~(options : Melange_edn_melange.map Melange_edn_melange.t) =
  invoke config
    (thread_api_method "cli-list-properties")
    (Vec.of_array [| repo_value repo; Edn_util.any options |])

let thread_api_cli_list_tags config ~(repo : Cli_primitive.repo)
    ~(options : Melange_edn_melange.map Melange_edn_melange.t) =
  invoke config
    (thread_api_method "cli-list-tags")
    (Vec.of_array [| repo_value repo; Edn_util.any options |])

let thread_api_cli_list_tasks config ~(repo : Cli_primitive.repo)
    ~(options : Melange_edn_melange.map Melange_edn_melange.t) =
  invoke config
    (thread_api_method "cli-list-tasks")
    (Vec.of_array [| repo_value repo; Edn_util.any options |])

let thread_api_create_or_open_db config ~(repo : Cli_primitive.repo)
    ~(options : Melange_edn_melange.map Melange_edn_melange.t) =
  invoke config
    (thread_api_method "create-or-open-db")
    (Vec.of_array [| repo_value repo; Edn_util.any options |])

let thread_api_db_sync_download_graph_by_id config ~(repo : Cli_primitive.repo)
    ~graph_id ~graph_e2ee ~schema_version =
  invoke config
    (thread_api_method "db-sync-download-graph-by-id")
    (Vec.of_array
       [|
         repo_value repo;
         Edn_util.string graph_id;
         Edn_util.bool graph_e2ee;
         Edn_util.bool false;
         Option.fold ~none:Edn_util.nil ~some:Edn_util.string schema_version;
       |])

let thread_api_db_sync_ensure_user_rsa_keys ?options config =
  let args =
    match options with
    | None -> Vec.empty
    | Some options -> Vec.singleton (Edn_util.any options)
  in
  invoke config (thread_api_method "db-sync-ensure-user-rsa-keys") args

let thread_api_db_sync_grant_graph_access config ~(repo : Cli_primitive.repo)
    ~graph_id ~email =
  invoke config
    (thread_api_method "db-sync-grant-graph-access")
    (Vec.of_array
       [| repo_value repo; Edn_util.string graph_id; Edn_util.string email |])

let thread_api_db_sync_list_remote_graphs config =
  invoke config (thread_api_method "db-sync-list-remote-graphs") Vec.empty

let thread_api_db_sync_request_asset_download config
    ~(repo : Cli_primitive.repo) ~asset_uuid =
  invoke config
    (thread_api_method "db-sync-request-asset-download")
    (Vec.of_array [| repo_value repo; Edn_util.uuid asset_uuid |])

let thread_api_db_sync_start config ~(repo : Cli_primitive.repo) =
  invoke config
    (thread_api_method "db-sync-start")
    (Vec.singleton (repo_value repo))

let thread_api_db_sync_status config ~(repo : Cli_primitive.repo) =
  invoke config
    (thread_api_method "db-sync-status")
    (Vec.singleton (repo_value repo))

let thread_api_db_sync_stop config =
  invoke config (thread_api_method "db-sync-stop") Vec.empty

let thread_api_db_sync_upload_graph config ~(repo : Cli_primitive.repo) =
  invoke config
    (thread_api_method "db-sync-upload-graph")
    (Vec.singleton (repo_value repo))

let thread_api_export_edn config ~(repo : Cli_primitive.repo)
    ~(options : Melange_edn_melange.map Melange_edn_melange.t) =
  invoke config
    (thread_api_method "export-edn")
    (Vec.of_array [| repo_value repo; caller_only options |])

let thread_api_get_block_parents config ~(repo : Cli_primitive.repo) ~block_id =
  invoke config
    (thread_api_method "get-block-parents")
    (Vec.of_array [| repo_value repo; Edn_util.int64 block_id |])

let thread_api_get_block_refs config ~(repo : Cli_primitive.repo) ~block_id =
  invoke config
    (thread_api_method "get-block-refs")
    (Vec.of_array [| repo_value repo; Edn_util.int64 block_id |])

let thread_api_get_tag_instance_count config ~repo ~tag_id =
  (* Use the tag page's visibility and inheritance rules without fetching rows
     or applying a saved view's filters. *)
  let options =
    Edn_util.map_vec
      (Vec.of_array
         [|
           (Edn_util.keyword "view-feature-type", Edn_util.keyword "class-objects");
           (Edn_util.keyword "view-for-id", Edn_util.int64 tag_id);
           (Edn_util.keyword "require-uuid?", Edn_util.bool true);
           (Edn_util.keyword "row-limit", Edn_util.int 0);
         |])
  in
  invoke config (thread_api_method "get-view-data")
    (Vec.of_array [| repo_value repo; Edn_util.nil; options |])
  >>= fun view ->
  match Edn_util.get_int view "count" with
  | Some count when count >= 0 -> Cli_effect.pure count
  | _ -> Cli_effect.error (Failure "Worker did not return a tag instance count")

let thread_api_get_e2ee_password config ~refresh_token =
  invoke config
    (thread_api_method "get-e2ee-password")
    (Vec.singleton (Edn_util.string refresh_token))

let thread_api_import_db_binary config ~(repo : Cli_primitive.repo) ~data =
  match Edn_util.as_sqlite_import_id data with
  | Some staging_id ->
      invoke config
        (thread_api_method "import-db-file")
        (Vec.of_array [| repo_value repo; Edn_util.string staging_id |])
  | None ->
      invoke config
        (thread_api_method "import-db-binary")
        (Vec.of_array [| repo_value repo; data |])

let thread_api_import_edn config ~(repo : Cli_primitive.repo) ~data =
  invoke config
    (thread_api_method "import-edn")
    (Vec.of_array [| repo_value repo; data |])

let thread_api_pull config ~(repo : Cli_primitive.repo)
    ~(selector : Melange_edn_melange.vector Melange_edn_melange.t) ~lookup =
  invoke config (thread_api_method "pull")
    (Vec.of_array [| repo_value repo; Edn_util.any selector; lookup |])

let thread_api_q config ~(repo : Cli_primitive.repo)
    ~(query : Melange_edn_melange.vector Melange_edn_melange.t) =
  invoke config (thread_api_method "q")
    (Vec.of_array [| repo_value repo; Edn_util.any query |])

let thread_api_query_custom config ~(repo : Cli_primitive.repo)
    ~(query : Melange_edn_melange.map Melange_edn_melange.t)
    ~(context : Melange_edn_melange.map Melange_edn_melange.t) =
  invoke config
    (thread_api_method "query-custom")
    (Vec.of_array
       [| repo_value repo; Edn_util.any query; Edn_util.any context |])

let thread_api_set_db_sync_config config ~config:sync_config =
  invoke config
    (thread_api_method "set-db-sync-config")
    (Vec.singleton (Edn_util.any sync_config))

let thread_api_sync_app_state config
    ~(auth_state : Melange_edn_melange.map Melange_edn_melange.t) =
  invoke config
    (thread_api_method "sync-app-state")
    (Vec.singleton (Edn_util.any auth_state))

let thread_api_validate_db config ~(repo : Cli_primitive.repo)
    ~(options : Melange_edn_melange.map Melange_edn_melange.t) =
  invoke config
    (thread_api_method "validate-db")
    (Vec.of_array [| repo_value repo; caller_only options |])

let thread_api_verify_and_save_e2ee_password config ~refresh_token ~password =
  invoke config
    (thread_api_method "verify-and-save-e2ee-password")
    (Vec.of_array [| Edn_util.string refresh_token; Edn_util.string password |])

let value_get_string_key key value =
  match Edn_util.as_map value with
  | Some fields ->
      Vec.find_map
        (fun (field_key, value) ->
          match
            (Edn_util.as_string_like field_key, Edn_util.as_string value)
          with
          | Some field, Some value when field = key -> Some value
          | _ -> None)
        fields
  | None -> None

let keyword_from_string value = Edn_util.keyword_t (transit_keyword_name value)

let decode_event_payload payload =
  try value_of_transit_string payload with _ -> Edn_util.string payload

let max_non_progress_event_decode_bytes = 256 * 1024

let decode_event event_text =
  let data_line =
    Vec.split_on_char '\n' event_text
    |> Vec.find_map (fun line ->
        if starts_with ~prefix:"data: " line then
          Some (String.sub line 6 (String.length line - 6))
        else None)
  in
  match data_line with
  | None -> None
  | Some data -> (
      try
        let json = Js.Json.parseExn data in
        let event_type =
          Option.bind (Js.Json.decodeObject json) (fun object_ ->
              Json_util.string_field object_ "type")
        in
        match event_type with
        | Some event_type
          when event_type <> "rtc-log"
               && String.length data > max_non_progress_event_decode_bytes ->
            Some (keyword_from_string event_type, Edn_util.nil)
        | _ -> (
            let event = Json_util.value_of_json json in
            let decoded_payload =
              match value_get_string_key "payload" event with
              | Some payload -> decode_event_payload payload
              | None -> Edn_util.nil
            in
            match Edn_util.as_vector decoded_payload with
            | Some values when Vec.length values = 2 -> (
                let event_type_value = Vec.nth values 0 in
                let payload = Vec.nth values 1 in
                match Edn_util.as_keyword_t event_type_value with
                | Some event_type -> Some (event_type, payload)
                | None -> None)
            | _ -> (
                match value_get_string_key "type" event with
                | Some event_type ->
                    Some (keyword_from_string event_type, decoded_payload)
                | None -> None))
      with _ -> None)

let split_sse_events buffer =
  let rec loop start acc =
    match find_substring_from ~needle:"\n\n" buffer start with
    | None ->
        (acc, String.sub buffer start (String.length buffer - start))
    | Some idx ->
        let event_text = String.sub buffer start (idx - start) in
        loop (idx + 2) (Vec.push_back acc event_text)
  in
  loop 0 Vec.empty

let dispatch_event on_event event_type payload =
  Cli_effect.async (fun () ->
      Cli_effect.catch (on_event event_type payload) (fun _ ->
          Cli_effect.pure ()))

let consume_sse_chunk on_event buffer chunk =
  let events, rest = split_sse_events (!buffer ^ chunk) in
  buffer := rest;
  Vec.iter
    (fun event_text ->
      match decode_event event_text with
      | Some (event_type, payload) -> dispatch_event on_event event_type payload
      | None -> ())
    events

let connect_events config on_event =
  let base_url = normalize_base_url config.base_url in
  let buffer = ref "" in
  Cli_effect.map
    (fun (subscription : Cli_platform.Events.subscription) ->
      { close = subscription.close })
    (Cli_platform.Events.connect ~url:(base_url ^ "/v1/events")
       ~on_chunk:(consume_sse_chunk on_event buffer))

let normalize_format format = Edn_util.keyword_to_string format |> String.trim

let write_file_text path content =
  Cli_unix.write_text_file path content

let read_file_text path = Cli_unix.read_text_file path
let write_file_binary path content = Cli_unix.write_binary_file path content
let read_file_binary path = Bytes.of_string (Cli_unix.read_binary_file path)

let bytes_of_output_data value =
  match (Edn_util.as_bytes value, Edn_util.as_string value) with
  | Some bytes, _ -> Bytes.to_string bytes
  | _, Some value -> value
  | _ -> Melange_edn_melange.to_edn_string value

let unsupported_output_format format =
  Error.make Error.Unsupported_output_format
    ("unsupported output format: " ^ format)

let unsupported_input_format format =
  Error.make Error.Unsupported_input_format
    ("unsupported input format: " ^ format)

let write_output ~format ~path ~data =
  let format = normalize_format format in
  try
    let result =
      match format with
      | "edn" ->
          write_file_text path (E.to_edn_string (edn_of_value data));
          Ok ()
      | "db" | "sqlite" ->
          write_file_binary path (bytes_of_output_data data);
          Ok ()
      | _ -> Error (unsupported_output_format format)
    in
    Cli_effect.pure result
  with exn -> Cli_effect.pure (Error (Error.exception_error exn))

let read_input ~format ~path =
  let format = normalize_format format in
  try
    let result =
      match format with
      | "edn" ->
          let content = read_file_text path in
          Ok (Edn_util.of_edn_string content |> value_of_edn)
      | "db" | "sqlite" -> Ok (Edn_util.bytes (read_file_binary path))
      | _ -> Error (unsupported_input_format format)
    in
    Cli_effect.pure result
  with exn -> Cli_effect.pure (Error (Error.exception_error exn))
