let raw_config_string config keys =
  match config.Cli_config.raw_file_config with
  | None -> None
  | Some value -> Vec.find_map (Edn_util.get_string value) keys

let default_oauth_domain = "logseq-prod.auth.us-east-1.amazoncognito.com"
let default_oauth_client_id = "69cs1lgme7p8kbgld8n5kseii6"
let default_api_http_base = "https://api.logseq.io"

let normalize_base_url value =
  let value = String.trim value in
  if value <> "" && value.[String.length value - 1] = '/' then
    String.sub value 0 (String.length value - 1)
  else value

let oauth_domain_base config =
  match
    raw_config_string config (Vec.of_array [| "oauth-domain"; "domain" |])
  with
  | Some domain when String.trim domain <> "" -> "https://" ^ String.trim domain
  | _ -> "https://" ^ default_oauth_domain

let raw_http_base config = raw_config_string config (Vec.singleton "http-base")

let configured_http_base config =
  match raw_http_base config with
  | Some base when String.trim base <> "" -> Some base
  | _ -> (
      match config.Cli_config.http_base with
      | Some base
        when String.trim base <> ""
             && normalize_base_url base <> default_api_http_base ->
          Some base
      | _ -> None)

let oauth_endpoint_base config =
  Option.value (configured_http_base config) ~default:(oauth_domain_base config)

let token_endpoint config =
  match
    raw_config_string config
      (Vec.of_array [| "oauth-token-endpoint"; "token-endpoint" |])
  with
  | Some endpoint when String.trim endpoint <> "" -> Some endpoint
  | _ -> Some (normalize_base_url (oauth_endpoint_base config) ^ "/oauth2/token")

let logout_endpoint config =
  match
    raw_config_string config
      (Vec.of_array [| "oauth-logout-endpoint"; "logout-endpoint" |])
  with
  | Some endpoint when String.trim endpoint <> "" -> Some endpoint
  | _ -> Some (normalize_base_url (oauth_endpoint_base config) ^ "/logout")

let oauth_client_id config =
  match
    raw_config_string config (Vec.of_array [| "oauth-client-id"; "client-id" |])
  with
  | Some client_id when String.trim client_id <> "" -> Some client_id
  | _ -> Some default_oauth_client_id

let authorize_endpoint config =
  match
    raw_config_string config
      (Vec.of_array [| "oauth-authorize-endpoint"; "authorize-endpoint" |])
  with
  | Some endpoint when String.trim endpoint <> "" -> Some endpoint
  | _ ->
      Some
        (normalize_base_url (oauth_endpoint_base config) ^ "/oauth2/authorize")

let oauth_scope config =
  Option.value
    (raw_config_string config (Vec.of_array [| "oauth-scope"; "scope" |]))
    ~default:"email openid phone"
