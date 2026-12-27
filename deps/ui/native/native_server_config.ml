(* Native desktop API server configuration. The file is intentionally
   EDN-shaped like the desktop configs.edn contract, but lives in the
   native app's own state directory. *)

type token =
  { server_token_name : string
  ; server_token_value : string
  }

type config =
  { host : string
  ; port : int
  ; tokens : token list
  ; autostart : bool
  ; mcp_enabled : bool
  }

type patch =
  { patch_host : string option
  ; patch_port : int option
  ; patch_tokens : token list option
  ; patch_autostart : bool option
  ; patch_mcp_enabled : bool option
  }

let empty_patch =
  { patch_host = None
  ; patch_port = None
  ; patch_tokens = None
  ; patch_autostart = None
  ; patch_mcp_enabled = None
  }

let default =
  { host = "127.0.0.1"; port = 12315; tokens = []; autostart = false; mcp_enabled = false }

let path () =
  match Sys.getenv_opt "LOGSEQ_SERVER_CONFIG" with
  | Some path when path <> "" -> path
  | Some _ -> invalid_arg "LOGSEQ_SERVER_CONFIG must not be empty"
  | None -> Filename.concat (Platform_native.app_support_dir ()) "configs.edn"

let mkdir_p path =
  let rec go path =
    if path <> "" && path <> "/" && not (Sys.file_exists path) then begin
      go (Filename.dirname path);
      try Unix.mkdir path 0o700 with Unix.Unix_error (Unix.EEXIST, _, _) -> ()
    end
  in
  go path

let read_file path =
  if not (Sys.file_exists path) then ""
  else
    let ic = open_in_bin path in
    Fun.protect
      ~finally:(fun () -> close_in_noerr ic)
      (fun () -> really_input_string ic (in_channel_length ic))

let write_file path text =
  let directory = Filename.dirname path in
  mkdir_p directory;
  let temporary, oc =
    Filename.open_temp_file ~mode:[ Open_binary ] ~perms:0o600 ~temp_dir:directory
      "logseq-server-config-" ".tmp"
  in
  try
    output_string oc text;
    flush oc;
    Unix.fsync (Unix.descr_of_out_channel oc);
    close_out oc;
    Unix.rename temporary path
  with exn ->
    close_out_noerr oc;
    if Sys.file_exists temporary then Sys.remove temporary;
    raise exn

let bool_value = function Wire.Bool b -> Some b | _ -> None

let token_of_wire = function
  | Wire.String value -> Some { server_token_name = ""; server_token_value = value }
  | Wire.Map _ as item -> (
      match Wire.map_get_string item "value" with
      | Some value ->
          Some
            { server_token_name = Option.value ~default:"" (Wire.map_get_string item "name")
            ; server_token_value = value
            }
      | None -> None)
  | _ -> None

let token_values = function
  | Wire.Array items | Wire.List items | Wire.Set items ->
      List.filter_map token_of_wire items
  | _ -> []

let string_setting w key fallback =
  match Wire.get w key with
  | None -> fallback
  | Some (Wire.String value) -> value
  | Some _ -> invalid_arg (key ^ " must be a string")

let parse_decimal_int value =
  let trimmed = String.trim value in
  if trimmed = "" || not (String.for_all (function '0' .. '9' -> true | _ -> false) trimmed)
  then None
  else int_of_string_opt trimmed

let int_setting w key fallback =
  match Wire.get w key with
  | None -> fallback
  | Some (Wire.Int value) -> value
  | Some (Wire.Int64 value) -> Int64.to_int value
  | Some (Wire.String value) -> (
      match parse_decimal_int value with
      | Some parsed -> parsed
      | None -> invalid_arg (key ^ " must be an integer"))
  | Some _ -> invalid_arg (key ^ " must be an integer")

let bool_setting w key fallback =
  match Wire.get w key with
  | None -> fallback
  | Some value -> (
      match bool_value value with
      | Some value -> value
      | None -> invalid_arg (key ^ " must be a boolean"))

let config_of_wire ?(patch = empty_patch) (w : Wire.t) : config =
  let host =
    match patch.patch_host with
    | Some host -> host
    | None -> string_setting w "server/host" default.host
  in
  let port =
    match patch.patch_port with
    | Some port -> port
    | None -> int_setting w "server/port" default.port
  in
  if host = "" then invalid_arg "server host must not be empty";
  if port < 0 || port > 65535 then invalid_arg "server port is out of range";
  { host
  ; port
  ; tokens =
      (match patch.patch_tokens with
       | Some tokens -> tokens
       | None -> (
           match Wire.get w "server/tokens" with
           | Some value -> token_values value
           | None -> default.tokens))
  ; autostart =
      (match patch.patch_autostart with
       | Some autostart -> autostart
       | None -> bool_setting w "server/autostart" default.autostart)
  ; mcp_enabled =
      (match patch.patch_mcp_enabled with
       | Some mcp_enabled -> mcp_enabled
       | None -> bool_setting w "server/mcp-enabled?" default.mcp_enabled)
  }

let wire_of_config (config : config) : Wire.t =
  Wire.Map
    [ Wire.kw "server/host", Wire.String config.host
    ; Wire.kw "server/port", Wire.Int config.port
    ; Wire.kw "server/tokens", Wire.Array
        (List.map
           (fun token ->
             Wire.Map
               [ Wire.kw "name", Wire.String token.server_token_name
               ; Wire.kw "value", Wire.String token.server_token_value
               ])
           config.tokens)
    ; Wire.kw "server/autostart", Wire.Bool config.autostart
    ; Wire.kw "server/mcp-enabled?", Wire.Bool config.mcp_enabled
    ]

let server_key_names =
  [ "server/host"; "server/port"; "server/tokens"; "server/autostart"; "server/mcp-enabled?" ]

let is_server_key = function
  | Wire.Keyword key | Wire.String key | Wire.Symbol key -> List.mem key server_key_names
  | _ -> false

let merge_server_config existing config =
  let server_entries =
    match wire_of_config config with
    | Wire.Map entries -> entries
    | _ -> []
  in
  match existing with
  | Wire.Map entries ->
      Wire.Map
        (List.filter (fun (key, _) -> not (is_server_key key)) entries @ server_entries)
  | _ -> Wire.Map server_entries

let load ?(path = path ()) () : config =
  let body = read_file path in
  if String.trim body = "" then default
  else config_of_wire (Edn.parse_exact body)

let save ?(path = path ()) (config : config) : unit =
  if config.host = "" then invalid_arg "server host must not be empty";
  if config.port < 0 || config.port > 65535 then invalid_arg "server port is out of range";
  let existing =
    let body = read_file path in
    if String.trim body = "" then Wire.Map [] else Edn.parse_exact body
  in
  write_file path (Edn.pretty (merge_server_config existing config))

(* Re-read the file while applying the patch so replacement values can repair
   invalid stored fields and unrelated settings do not come from stale memory. *)
let save_patch ?(path = path ()) (patch : patch) : config =
  let body = read_file path in
  let wire = if String.trim body = "" then Wire.Map [] else Edn.parse_exact body in
  let updated = config_of_wire ~patch wire in
  save ~path updated;
  updated

let bearer_token authorization =
  match authorization with
  | None -> None
  | Some header ->
      let prefix = "bearer" in
      let n = String.length header in
      if n < 7 || String.lowercase_ascii (String.sub header 0 6) <> prefix then None
      else
        let rec skip i =
          if i < n && (header.[i] = ' ' || header.[i] = '\t') then skip (i + 1) else i
        in
        let start = skip 6 in
        if start = 6 || start >= n then None
        else
          let token = String.sub header start (n - start) in
          if String.trim token = token && token <> "" && not (String.contains token ' ')
          then Some token
          else None

let validate_auth_token ~tokens authorization =
  match bearer_token authorization with
  | Some token -> List.exists (fun entry -> String.equal token entry.server_token_value) tokens
  | None -> false

let random_hex count =
  let bytes = Mirage_crypto_rng_unix.getrandom count in
  let hex = "0123456789abcdef" in
  String.init (count * 2) (fun n ->
    let byte = Char.code bytes.[n / 2] in
    hex.[if n mod 2 = 0 then byte lsr 4 else byte land 15])
